// The shaders of an app in Teal (Pen:shade of cosmic/ui.tl), in the worker of its program: WebGPU draws one on a canvas of its own, which
// surface.js puts on the app's. A shader reaches the numbers and bytes that its app gave it, and nothing else.
const SHADERS_MOST = 16;
/** What stands after the app's own text, so that its lines keep their numbers. */
const FRAME = `
struct Surface { size: vec2f, scale: f32 }
@group(0) @binding(0) var<uniform> surface: Surface;
@group(0) @binding(1) var<storage, read> values: array<f32>;
@group(0) @binding(2) var<storage, read> data: array<u32>;
@vertex fn surface_corner(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f { return vec4f(f32(i & 1u) * 4 - 1, f32(i >> 1u) * 4 - 1, 0, 1); }
@fragment fn surface_color(@builtin(position) at: vec4f) -> @location(0) vec4f { let c = clamp(color(at.xy / surface.scale), vec4f(0), vec4f(1)); return vec4f(c.rgb * c.a, c.a); }`;

export class Shaders {
  /** `say` tells what went wrong, and `ready` that what could not be drawn before can be now, or never. */
  constructor(say, ready) { Object.assign(this, {say, ready, device: navigator.gpu ? null : false, all: new Map()}); }
  /** Whether a shader may draw here. Where the browser has WebGPU, that is known once the first is there. */
  get can() { return this.device !== false; }
  async open() {
    const fails = () => { this.device = false; this.ready(); };
    try {
      const device = await (await navigator.gpu.requestAdapter())?.requestDevice();
      if (!device) return fails();
      // One that keeps the card too long loses it, and is not begun again.
      device.lost.then(({message}) => { this.say(`the graphics card stopped: ${message}`); fails(); });
      device.onuncapturederror = ({error}) => this.say(`a shader failed: ${error.message}`);
      const format = navigator.gpu.getPreferredCanvasFormat(), canvas = new OffscreenCanvas(1, 1), context = canvas.getContext('webgpu');
      context.configure({device, format, alphaMode: 'premultiplied'});
      const group = device.createBindGroupLayout({entries: ['uniform', 'read-only-storage', 'read-only-storage'].map((type, binding) => ({binding, visibility: GPUShaderStage.FRAGMENT, buffer: {type}}))});
      Object.assign(this, {format, canvas, context, group, layout: device.createPipelineLayout({bindGroupLayouts: [group]}), device}); this.ready();
    } catch (error) { this.say(`no shader can draw: ${error.message}`); fails(); }
  }
  /** The pipeline of `code`; null while it is made, and false where it is none. */
  made(code) {
    if (this.all.has(code)) return this.all.get(code);
    if (this.all.size >= SHADERS_MOST) this.all.clear();
    this.all.set(code, null);
    const {device, layout, format} = this; device.pushErrorScope('validation');
    const module = device.createShaderModule({code: code + FRAME}); device.popErrorScope();
    device.createRenderPipelineAsync({layout, vertex: {module, entryPoint: 'surface_corner'}, fragment: {module, entryPoint: 'surface_color', targets: [{format}]}})
      .catch(async error => {
        const wrong = (await module.getCompilationInfo()).messages.filter(({type}) => type === 'error');
        this.say(`a shader is wrong: ${wrong.slice(0, 5).map(({lineNum, linePos, message}) => `${lineNum}:${linePos}: ${message}`).join('; ') || error.message}`); return false;
      }).then(pipeline => { this.all.set(code, pipeline); this.ready(); });
    return null;
  }
  buffer(bytes, usage) {
    const buffer = this.device.createBuffer({size: Math.max(16, Math.ceil(bytes.byteLength / 4) * 4), usage: usage | GPUBufferUsage.COPY_DST, mappedAtCreation: true});
    new Uint8Array(buffer.getMappedRange()).set(new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)); buffer.unmap();
    return buffer;
  }
  /** What `code` draws for `one`, a surface, or null where it is not there yet, or cannot be. `values` are numbers. */
  draw(one, code, values) {
    if (!this.device) { if (this.device === null) this.opens ??= this.open(); return null; }
    const pipeline = this.made(code), {device, canvas, context} = this;
    if (!pipeline) return null;
    const {width, height} = one.pen.canvas; if (canvas.width !== width || canvas.height !== height) { canvas.width = width; canvas.height = height; }
    one.held ??= this.buffer(one.data ?? new Uint8Array(4), GPUBufferUsage.STORAGE);
    const own = [this.buffer(new Float32Array([one.wide, one.tall, one.scale, 0]), GPUBufferUsage.UNIFORM), this.buffer(new Float32Array(values), GPUBufferUsage.STORAGE)];
    const encoder = device.createCommandEncoder(), pass = encoder.beginRenderPass({colorAttachments: [{view: context.getCurrentTexture().createView(), loadOp: 'clear', storeOp: 'store'}]});
    pass.setPipeline(pipeline); pass.setBindGroup(0, device.createBindGroup({layout: this.group, entries: [...own, one.held].map((buffer, binding) => ({binding, resource: {buffer}}))}));
    pass.draw(3); pass.end(); device.queue.submit([encoder.finish()]);
    for (const buffer of own) buffer.destroy();
    return canvas;
  }
}
