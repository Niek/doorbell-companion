import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { afterEach, describe, it } from 'node:test';
import worker from './src/index.js';

const { privateKey: rsaKey } = crypto.generateKeyPairSync('rsa', {
  modulusLength: 2048,
  privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
  publicKeyEncoding: { type: 'spki', format: 'pem' },
});

const { privateKey: ecKey } = crypto.generateKeyPairSync('ec', {
  namedCurve: 'prime256v1',
  privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
  publicKeyEncoding: { type: 'spki', format: 'pem' },
});

const firebaseEnv = {
  FIREBASE_SERVICE_ACCOUNT: JSON.stringify({
    project_id: 'test-project',
    client_email: 'relay@test-project.iam.gserviceaccount.com',
    private_key: rsaKey,
  }),
};

const apnsEnv = {
  APNS_AUTH: JSON.stringify({
    team_id: 'TEAM123456',
    key_id: 'KEY1234567',
    private_key: ecKey,
  }),
};

const validAndroidBody = {
  push_token: 'fcm-token-0123456789abcdef',
  registration_info: { app_id: 'nl.niek.doorbellcompanion' },
  data: {
    type: 'doorbell_ring',
    camera_entity_id: 'camera.front_door',
    doorbell_name: 'Front Door',
    event_ms: '1700000000000',
  },
};

const validIosBody = {
  push_token: `production:${'ab'.repeat(32)}`,
  registration_info: { app_id: 'nl.niek.doorbellcompanion' },
  data: {
    type: 'doorbell_ring',
    camera_entity_id: 'camera.front_door',
    doorbell_name: 'Front Door',
  },
};

const postJson = (path, body) => new Request(`https://relay.example.com${path}`, {
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify(body),
});

const originalFetch = globalThis.fetch;

afterEach(() => {
  globalThis.fetch = originalFetch;
});

describe('Doorbell Companion push relay', () => {
  it('serves OAuth callback pages for /android and /ios', async () => {
    for (const [path, platform] of [['/android', 'Android'], ['/ios', 'iOS']]) {
      const res = await worker.fetch(new Request(`https://relay.example.com${path}`), {});
      assert.equal(res.status, 200);
      const html = await res.text();
      assert.match(html, /rel="redirect_uri" href="doorbell-companion:\/\/auth-callback"/);
      assert.match(html, new RegExp(`Doorbell Companion for ${platform}`));
    }
  });

  it('rejects unknown routes, wrong methods, and invalid payloads', async () => {
    assert.equal((await worker.fetch(new Request('https://relay.example.com/unknown'), {})).status, 404);
    assert.equal((await worker.fetch(new Request('https://relay.example.com/push'), {})).status, 405);

    const badJson = new Request('https://relay.example.com/push', { method: 'POST', body: '{bad' });
    assert.equal((await worker.fetch(badJson, firebaseEnv)).status, 400);

    const wrongApp = { ...validAndroidBody, registration_info: { app_id: 'com.other.app' } };
    assert.equal((await worker.fetch(postJson('/push', wrongApp), firebaseEnv)).status, 403);

    const badCamera = { ...validAndroidBody, data: { ...validAndroidBody.data, camera_entity_id: 'light.porch' } };
    assert.equal((await worker.fetch(postJson('/push', badCamera), firebaseEnv)).status, 400);

    const shortAndroidToken = { ...validAndroidBody, push_token: 'short' };
    assert.equal((await worker.fetch(postJson('/push', shortAndroidToken), firebaseEnv)).status, 400);

    const badIosToken = { ...validIosBody, push_token: 'invalid:1234' };
    assert.equal((await worker.fetch(postJson('/push/ios', badIosToken), apnsEnv)).status, 400);
  });

  it('coalesces cold-start Google OAuth fetches, filters invalid event_ms, and evicts token on 401', async () => {
    let oauthCalls = 0;
    let fcmCalls = 0;
    let failFcmWith401 = false;
    let lastFcmPayload = null;

    globalThis.fetch = async (url, opts) => {
      if (String(url).startsWith('https://oauth2.googleapis.com/token')) {
        oauthCalls += 1;
        return Response.json({ access_token: `tok-${oauthCalls}`, expires_in: 3600 });
      }
      if (String(url).includes('fcm.googleapis.com')) {
        fcmCalls += 1;
        lastFcmPayload = JSON.parse(opts.body);
        if (failFcmWith401) {
          return new Response('unauthorized', { status: 401 });
        }
        return Response.json({ name: 'projects/test-project/messages/1' });
      }
      throw new Error(`Unexpected fetch URL: ${url}`);
    };

    // Parallel cold-start pushes should share a single OAuth token fetch.
    const [r1, r2] = await Promise.all([
      worker.fetch(postJson('/push', validAndroidBody), firebaseEnv),
      worker.fetch(postJson('/push', {
        ...validAndroidBody,
        data: { ...validAndroidBody.data, event_ms: 'not-a-timestamp'.repeat(50) },
      }), firebaseEnv),
    ]);
    assert.equal(r1.status, 200);
    assert.equal(r2.status, 200);
    assert.equal(oauthCalls, 1);
    assert.equal(fcmCalls, 2);
    assert.equal(lastFcmPayload.message.data.event_ms, undefined);

    // 401 from FCM should evict the cached token so the next push refreshes it.
    failFcmWith401 = true;
    const failed = await worker.fetch(postJson('/push', validAndroidBody), firebaseEnv);
    assert.equal(failed.status, 502);

    failFcmWith401 = false;
    const recovered = await worker.fetch(postJson('/push', validAndroidBody), firebaseEnv);
    assert.equal(recovered.status, 200);
    assert.equal(oauthCalls, 2);
  });

  it('sends iOS VoIP pushes and evicts cached APNs JWT on 403', async () => {
    let apnsCalls = 0;
    let failStatus = 0;

    globalThis.fetch = async (url, opts) => {
      assert.match(String(url), /^https:\/\/api\.push\.apple\.com\/3\/device\//);
      assert.equal(opts.headers['apns-topic'], 'nl.niek.doorbellcompanion.voip');
      apnsCalls += 1;
      if (failStatus) {
        return Response.json({ reason: 'ExpiredProviderToken' }, { status: failStatus });
      }
      return new Response('', { status: 200 });
    };

    const first = await worker.fetch(postJson('/push/ios', validIosBody), apnsEnv);
    assert.equal(first.status, 200);
    assert.match(first.headers.get('Server-Timing'), /desc="miss"/);

    const second = await worker.fetch(postJson('/push/ios', validIosBody), apnsEnv);
    assert.equal(second.status, 200);
    assert.match(second.headers.get('Server-Timing'), /desc="hit"/);

    failStatus = 403;
    const rejected = await worker.fetch(postJson('/push/ios', validIosBody), apnsEnv);
    assert.equal(rejected.status, 502);

    failStatus = 0;
    const refreshed = await worker.fetch(postJson('/push/ios', validIosBody), apnsEnv);
    assert.equal(refreshed.status, 200);
    assert.match(refreshed.headers.get('Server-Timing'), /desc="miss"/);
    assert.equal(apnsCalls, 4);
  });
});
