// Gives voice.js the sound of the microphone, a twentieth of a second at a time.
registerProcessor('ear', class extends AudioWorkletProcessor {
  constructor() { super(); this.part = new Float32Array(800); this.size = 0; }
  process([[sound]]) {
    for (const one of sound ?? []) { this.part[this.size++] = one; if (this.size === this.part.length) { this.port.postMessage(this.part); this.size = 0; } }
    return true;
  }
});
