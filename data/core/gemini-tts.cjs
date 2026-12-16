// One private Machine job. Return only audio or an exit code, never Google's response text.
const { spawnSync } = require('node:child_process');
const { readFileSync } = require('node:fs');

async function speak() {
  const input = readFileSync(0, 'utf8');
  const split = input.indexOf('\n');
  if (split <= 0) return 1;
  const response = await fetch('https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash-lite-tts:generateContent', {
    method: 'POST', redirect: 'error', signal: AbortSignal.timeout(240000),
    headers: { 'Content-Type': 'application/json', 'x-goog-api-key': input.slice(0, split) },
    body: JSON.stringify({
      contents: [{ role: 'user', parts: [{ text: input.slice(split + 1) }] }],
      generationConfig: { responseModalities: ['AUDIO'], speechConfig: { voiceConfig: { voice: 'en-gb-assistant-1' } } }
    })
  });
  if (!response.ok) return ({ 429: 2, 400: 3, 401: 4, 403: 4 })[response.status] || 1;
  const candidate = (await response.json()).candidates?.[0];
  if (candidate?.finishReason !== 'STOP') return 3;
  const audio = candidate.content?.parts?.[0]?.inlineData;
  if (audio?.mimeType !== 'audio/wav' || !audio.data) return 1;
  // A full-length WAV can exceed the Machine's 16 MiB frame limit. Send one seekable, constant-rate MP3.
  const encoded = spawnSync(process.argv[2], ['-v', 'error', '-nostdin', '-protocol_whitelist', 'pipe', '-f', 'wav',
    '-i', 'pipe:0', '-map', '0:a:0', '-c:a', 'libmp3lame', '-b:a', '96k', '-f', 'mp3', 'pipe:1'], {
    input: Buffer.from(audio.data, 'base64'), windowsHide: true, maxBuffer: 15 * 1024 * 1024, timeout: 30000
  });
  if (encoded.status !== 0 || !encoded.stdout.length) return 1;
  process.stdout.write(encoded.stdout);
  return 0;
}

speak().then(code => { process.exitCode = code; }, () => { process.exitCode = 1; });
