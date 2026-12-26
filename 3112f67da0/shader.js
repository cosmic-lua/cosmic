// The shaders of an app in Teal (Pen:shade of cosmic/ui.tl), in the worker of its program: WebGPU draws one on a canvas of its own, which
// surface.js puts on the app's. A shader reaches the numbers and bytes that its app gave it, and nothing else. What it cannot be kept from is to
// hold the card, which all windows share, for one frame: one that took too long by the card's own clock is not drawn again. Where the card has none, the
// browser alone stops such a shader.
const SHADERS_MOST = 64, FRAME_MOST_NS = 1e9, CLOCK = 'timestamp-query';
/** What stands after the app's own text, so that its lines keep their numbers. */
const FRAME = `
struct Surface { size: vec2f, scale: f32 }
@group(0) @binding(0) var<uniform> surface: Surface;
@group(0) @binding(1) var<storage, read> values: array<f32>;
@group(0) @binding(2) var<storage, read> data: array<u32>;
@vertex fn surface_corner(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f { return vec4f(f32(i & 1u) * 4 - 1, f32(i >> 1u) * 4 - 1, 0, 1); }
@fragment fn surface_color(@builtin(position) at: vec4f) -> @location(0) vec4f { let c = clamp(color(at.xy / surface.scale), vec4f(0), vec4f(1)); return vec4f(c.rgb * c.a, c.a); }`;

export class Shaders {
  /** `say` tells what went wrong, `ready` that what could not be drawn before can be now, or never, and `lost` that the card has no bytes now. */
  constructor(say, ready, lost) { Object.assign(this, {say, ready, lost, device: navigator.gpu ? null : false, all: new Map(), flying: 0, again: true}); }
  /** Whether a shader may draw here. Where the browser has WebGPU, that is known once the first is there. */
  get can() { return this.device !== false; }
  async open() {
    const fails = () => { this.device = false; this.ready(); };
    try {
      const adapter = await navigator.gpu.requestAdapter(), timed = !!adapter?.features.has(CLOCK), device = await adapter?.requestDevice({requiredFeatures: timed ? [CLOCK] : []});
      if (!device) return fails();
      device.lost.then(({message}) => {
        this.lost();
        // It may be that of another window that held the card, so this one begins once more, but not where it was at work itself.
        if (this.again && !this.flying) { this.again = false; this.device = this.opens = null; for (const [code, made] of this.all) if (made !== false) this.all.delete(code); return this.ready(); }
        this.say(`the graphics card stopped: ${message}`); fails();
      });
      device.onuncapturederror = ({error}) => this.say(`a shader failed: ${error.message}`);
      const format = navigator.gpu.getPreferredCanvasFormat(), canvas = new OffscreenCanvas(1, 1), context = canvas.getContext('webgpu');
      context.configure({device, format, alphaMode: 'premultiplied'});
      const group = device.createBindGroupLayout({entries: ['uniform', 'read-only-storage', 'read-only-storage'].map((type, binding) => ({binding, visibility: GPUShaderStage.FRAGMENT, buffer: {type}}))});
      Object.assign(this, {timed, format, canvas, context, group, none: device.createBuffer({size: 16, usage: GPUBufferUsage.STORAGE}), layout: device.createPipelineLayout({bindGroupLayouts: [group]}), device}); this.ready();
    } catch (error) { this.say(`no shader can draw: ${error.message}`); fails(); }
  }
  /** The pipeline of `code`; null while it is made, and false where it is none. */
  made(code) {
    if (this.all.has(code)) return this.all.get(code);
    if (this.all.size >= SHADERS_MOST) { this.say(`the app has more than ${SHADERS_MOST} shaders: what changes goes in its values, not in its text`); return false; }
    this.all.set(code, null);
    const {device, layout, format} = this; device.pushErrorScope('validation');
    const module = device.createShaderModule({code: code + FRAME}); device.popErrorScope();
    device.createRenderPipelineAsync({layout, vertex: {module, entryPoint: 'surface_corner'}, fragment: {module, entryPoint: 'surface_color', targets: [{format}]}})
      .catch(async error => {
        const wrong = ((await module.getCompilationInfo().catch(() => null))?.messages ?? []).filter(({type}) => type === 'error');
        this.say(`a shader is wrong: ${wrong.slice(0, 5).map(({lineNum, linePos, message}) => `${lineNum}:${linePos}: ${message}`).join('; ') || error.message}`); return false;
      }).then(pipeline => { if (this.device !== device) return; this.all.set(code, pipeline); this.ready(); });
    return null;
  }
  /** Whether `code` is not there yet, but may be soon. */
  waits(code) { return this.device === null || (this.can && this.all.get(code) === null); }
  buffer(bytes, usage) {
    const buffer = this.device.createBuffer({size: Math.max(16, Math.ceil(bytes.byteLength / 4) * 4), usage: usage | GPUBufferUsage.COPY_DST, mappedAtCreation: true});
    new Uint8Array(buffer.getMappedRange()).set(new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)); buffer.unmap();
    return buffer;
  }
  /** The bytes `data` on the card, or null where there is none yet. */
  keep(data) { return this.device ? this.buffer(data, GPUBufferUsage.STORAGE) : null; }
  /** What `code` draws for `one`, a surface, or null where it is not there yet, or cannot be. `values` are numbers. `one.drawn` resolves once the
   *  card is done with it. */
  draw(one, code, values) {
    if (!this.device) { if (this.device === null) this.opens ??= this.open(); return null; }
    const pipeline = this.made(code), {device, canvas, context} = this;
    if (!pipeline) return null;
    const {width, height} = one.pen.canvas; if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height; }
    const own = [this.buffer(new Float32Array([one.wide, one.tall, one.scale, 0]), GPUBufferUsage.UNIFORM), this.buffer(new Float32Array(values), GPUBufferUsage.STORAGE)];
    // The time of this pass alone: by the worker's clock, one would answer for the app's own work and for other windows.
    const clock = this.timed ? device.createQuerySet({type: 'timestamp', count: 2}) : null, [ticks, read] = clock ? [GPUBufferUsage.QUERY_RESOLVE | GPUBufferUsage.COPY_SRC, GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST].map(usage => device.createBuffer({size: 16, usage})) : [];
    const encoder = device.createCommandEncoder(), pass = encoder.beginRenderPass({colorAttachments: [{view: context.getCurrentTexture().createView(), loadOp: 'clear', storeOp: 'store'}], ...(clock && {timestampWrites: {querySet: clock, beginningOfPassWriteIndex: 0, endOfPassWriteIndex: 1}})});
    pass.setPipeline(pipeline); pass.setBindGroup(0, device.createBindGroup({layout: this.group, entries: [...own, one.held ?? this.none].map((buffer, binding) => ({binding, resource: {buffer}}))}));
    pass.draw(3); pass.end();
    if (clock) { encoder.resolveQuerySet(clock, 0, 2, ticks, 0); encoder.copyBufferToBuffer(ticks, 0, read, 0, 16); }
    device.queue.submit([encoder.finish()]);
    for (const buffer of own) buffer.destroy();
    this.flying++;
    one.drawn = (clock ? read.mapAsync(GPUMapMode.READ) : device.queue.onSubmittedWorkDone()).then(() => {
      const [from, to] = clock ? new BigUint64Array(read.getMappedRange()) : [0n, 0n], took = Number(to - from);
      if (took > FRAME_MOST_NS && this.all.get(code)) { this.all.set(code, false); this.say(`a shader took ${(took / 1e9).toFixed(1)} s, so it is not drawn again`); }
    }).catch(() => {}).then(() => { this.flying--; clock?.destroy(); ticks?.destroy(); read?.destroy(); });
    return canvas;
  }
}
