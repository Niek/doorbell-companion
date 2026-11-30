import worker from './src/index.js';

const port = Number(Deno.env.get('PORT') || 8787);

Deno.serve({ port }, (request) => worker.fetch(request, Deno.env.toObject()));
