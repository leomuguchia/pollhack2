import { solveChallenge } from './pow.js';
import { deriveKey } from './algorithms/web/pbkdf2.js';

self.onmessage = async ({ data: challenge }) => {
  try {
    const solution = await solveChallenge({ challenge, deriveKey, timeout: 25000 });
    self.postMessage(solution ? btoa(JSON.stringify({ challenge, solution })) : null);
  } catch {
    self.postMessage(null);
  }
};
