import worker from './src/index.js';

const env = Deno.env.toObject();
const port = Number(env.PORT || 8787);

Deno.serve({ port }, (request) => worker.fetch(request, env));
