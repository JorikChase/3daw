//! WebGPU renderer (Dawn, D40; written against the standard webgpu.h so wgpu-native still
//! builds, R4 — and wgpu-native is what Linux uses, docs/ports/README.md). One pipeline, one instanced draw. D49 summaries live in two growable read-only
//! storage buffers; colour ramps in a 256×4 RGBA texture; glyphs in an R8 atlas.
const std = @import("std");
const core = @import("core");
const draw = @import("draw.zig");
pub const c = @cImport({
    @cInclude("webgpu/webgpu.h");
});

const Instance = draw.Instance;
const glass_lut = @import("glass_lut.zig");

fn sv(s: []const u8) c.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}
fn svSlice(s: c.WGPUStringView) []const u8 {
    if (s.data == null) return "";
    const len = if (s.length == std.math.maxInt(usize)) std.mem.len(@as([*:0]const u8, @ptrCast(s.data))) else s.length;
    return @as([*]const u8, @ptrCast(s.data))[0..len];
}

/// Where a surface comes from: the window's native handle per OS (macOS CAMetalLayer, the
/// reference; Linux Xlib or Wayland; Windows HWND), docs/ports/README.md.
pub const SurfaceSource = union(enum) {
    metal: ?*anyopaque,
    xlib: struct { display: ?*anyopaque, window: u64 },
    wayland: struct { display: ?*anyopaque, surface: ?*anyopaque },
    hwnd: struct { hinstance: ?*anyopaque, hwnd: ?*anyopaque },
};

fn makeSurface(instance: c.WGPUInstance, src: SurfaceSource) c.WGPUSurface {
    var sd = std.mem.zeroes(c.WGPUSurfaceDescriptor);
    switch (src) {
        .metal => |layer| {
            var x = std.mem.zeroes(c.WGPUSurfaceSourceMetalLayer);
            x.chain.sType = c.WGPUSType_SurfaceSourceMetalLayer;
            x.layer = layer;
            sd.nextInChain = @ptrCast(&x.chain);
            return c.wgpuInstanceCreateSurface(instance, &sd);
        },
        .xlib => |v| {
            var x = std.mem.zeroes(c.WGPUSurfaceSourceXlibWindow);
            x.chain.sType = c.WGPUSType_SurfaceSourceXlibWindow;
            x.display = v.display;
            x.window = v.window;
            sd.nextInChain = @ptrCast(&x.chain);
            return c.wgpuInstanceCreateSurface(instance, &sd);
        },
        .wayland => |v| {
            var x = std.mem.zeroes(c.WGPUSurfaceSourceWaylandSurface);
            x.chain.sType = c.WGPUSType_SurfaceSourceWaylandSurface;
            x.display = v.display;
            x.surface = v.surface;
            sd.nextInChain = @ptrCast(&x.chain);
            return c.wgpuInstanceCreateSurface(instance, &sd);
        },
        .hwnd => |v| {
            var x = std.mem.zeroes(c.WGPUSurfaceSourceWindowsHWND);
            x.chain.sType = c.WGPUSType_SurfaceSourceWindowsHWND;
            x.hinstance = v.hinstance;
            x.hwnd = v.hwnd;
            sd.nextInChain = @ptrCast(&x.chain);
            return c.wgpuInstanceCreateSurface(instance, &sd);
        },
    }
}

pub const FrameTimes = struct { acquire_ns: u64 = 0, encode_ns: u64 = 0, submit_ns: u64 = 0, present_ns: u64 = 0, ok: bool = false };

pub fn nowNs() u64 {
    return core.rt.clockNs(8); // CLOCK_UPTIME_RAW
}

pub const Gpu = struct {
    instance: c.WGPUInstance,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    surface: c.WGPUSurface,
    format: c.WGPUTextureFormat,
    alpha_mode: c.WGPUCompositeAlphaMode,
    width: u32 = 0,
    height: u32 = 0,
    pipeline: c.WGPURenderPipeline,
    bgl: c.WGPUBindGroupLayout,
    bind_group: c.WGPUBindGroup = null,
    ubo: c.WGPUBuffer,
    ibuf: c.WGPUBuffer,
    ibuf_cap: usize,
    atlas_view: c.WGPUTextureView,
    ramp_view: c.WGPUTextureView,
    sampler: c.WGPUSampler,
    summ_buf: c.WGPUBuffer = null,
    summ_cap: usize = 0, // u32 words
    spec_buf: c.WGPUBuffer = null,
    spec_cap: usize = 0,
    ramp_rows: [2]f32 = .{ 0, 1 },
    /// R14 §6 Kind.plot samples, rewritten each frame (binding 6).
    plot_buf: c.WGPUBuffer = null,
    plot_cap: usize = 0, // f32 words
    /// Surface px → main-window px for Kind.plot (D68 detached windows draw a translated copy of
    /// the main draw list, but plot geometry lives in the shared buffer): offset x, y, 1/scale.
    plot_xform: [3]f32 = .{ 0, 0, 1 },
    /// R22 Liquid Glass (Kind.glass): the backdrop passes and the glass LUT (bindings 7-9).
    glass: Glass = .{},
    /// The draw list being encoded (encodeGlass reads the glass rects from it).
    encoding: []const Instance = &.{},
    /// The texture behind the view being encoded, when it can be copied from (glass backdrop).
    encoding_tex: c.WGPUTexture = null,
    /// Surface textures allow CopySrc (R22: then the backdrop is copied, not redrawn).
    surface_copy: bool = false,

    pub const Glass = struct {
        blit_pipe: c.WGPURenderPipeline = null,
        blur_pipe: c.WGPURenderPipeline = null,
        pass_bgl: c.WGPUBindGroupLayout = null,
        lin_sampler: c.WGPUSampler = null,
        /// 1×1 stand-ins for bindings 7/8 while the scene itself is being drawn
        dummy_view: c.WGPUTextureView = null,
        lut_buf: c.WGPUBuffer = null,
        lut_cap: usize = 0, // vec4f entries
        // per-size targets (scene full size, blur half size)
        w: u32 = 0,
        h: u32 = 0,
        scene: c.WGPUTexture = null,
        scene_view: c.WGPUTextureView = null,
        half_a: c.WGPUTexture = null,
        half_a_view: c.WGPUTextureView = null,
        half_b: c.WGPUTexture = null,
        half_b_view: c.WGPUTextureView = null,
        /// H/V uniforms of the blur (scene → half_a → half_b)
        blur_ubo: [2]c.WGPUBuffer = .{ null, null },
        blur_groups: [2]c.WGPUBindGroup = .{ null, null },
        blit_group: c.WGPUBindGroup = null,
        group: c.WGPUBindGroup = null, // ui bind group with the real backdrop views
        /// Test / evaluation hook: the scene texture holds an uploaded image instead of the
        /// instances before the first glass (tools/r22, docs/research/R22-liquid-glass.md).
        fixed_backdrop: bool = false,
        /// Blur tap spread (destination texels at half resolution).
        spread: f32 = 1.0,
    };

    fn pumpWait(g: *Gpu) void {
        c.wgpuInstanceProcessEvents(g.instance);
    }

    pub fn init(src_: SurfaceSource, width: u32, height: u32, transparent: bool, atlas_px: []const u8, atlas_w: u32, atlas_h: u32, ramps: []const u32, ramp_rows: u32, max_instances: usize) !Gpu {
        var g: Gpu = undefined;
        g.ramp_rows = .{ 0, 1 };
        g.summ_buf = null;
        g.spec_buf = null;
        g.summ_cap = 0;
        g.spec_cap = 0;
        g.bind_group = null;
        g.plot_buf = null;
        g.plot_cap = 0;
        g.plot_xform = .{ 0, 0, 1 };
        g.glass = .{};
        g.encoding = &.{};
        g.encoding_tex = null;
        g.surface_copy = false;
        g.instance = c.wgpuCreateInstance(null) orelse return error.NoInstance;
        g.surface = makeSurface(g.instance, src_) orelse return error.NoSurface;

        const A = struct {
            adapter: c.WGPUAdapter = null,
            done: bool = false,
            fn cb(status: c.WGPURequestAdapterStatus, adapter: c.WGPUAdapter, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const s: *@This() = @ptrCast(@alignCast(ud1));
                if (status != c.WGPURequestAdapterStatus_Success) std.log.err("webgpu adapter: {s}", .{svSlice(message)});
                s.adapter = adapter;
                s.done = true;
            }
        };
        var actx = A{};
        var aopts = std.mem.zeroes(c.WGPURequestAdapterOptions);
        aopts.featureLevel = c.WGPUFeatureLevel_Core;
        aopts.powerPreference = c.WGPUPowerPreference_HighPerformance;
        aopts.compatibleSurface = g.surface;
        // macOS: Metal. Elsewhere the implementation picks (wgpu-native: Vulkan, else GL; D3D12 on Windows).
        aopts.backendType = if (src_ == .metal) c.WGPUBackendType_Metal else c.WGPUBackendType_Undefined;
        var acb = std.mem.zeroes(c.WGPURequestAdapterCallbackInfo);
        acb.mode = c.WGPUCallbackMode_AllowProcessEvents;
        acb.callback = A.cb;
        acb.userdata1 = &actx;
        _ = c.wgpuInstanceRequestAdapter(g.instance, &aopts, acb);
        while (!actx.done) c.wgpuInstanceProcessEvents(g.instance);
        g.adapter = actx.adapter orelse return error.NoAdapter;

        const D = struct {
            device: c.WGPUDevice = null,
            done: bool = false,
            fn cb(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const s: *@This() = @ptrCast(@alignCast(ud1));
                if (status != c.WGPURequestDeviceStatus_Success) std.log.err("webgpu device: {s}", .{svSlice(message)});
                s.device = device;
                s.done = true;
            }
            fn onError(_: [*c]const c.WGPUDevice, kind: c.WGPUErrorType, message: c.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                std.log.err("webgpu error {d}: {s}", .{ kind, svSlice(message) });
            }
        };
        var dctx = D{};
        var dd = std.mem.zeroes(c.WGPUDeviceDescriptor);
        dd.uncapturedErrorCallbackInfo.callback = D.onError;
        var dcb = std.mem.zeroes(c.WGPURequestDeviceCallbackInfo);
        dcb.mode = c.WGPUCallbackMode_AllowProcessEvents;
        dcb.callback = D.cb;
        dcb.userdata1 = &dctx;
        _ = c.wgpuAdapterRequestDevice(g.adapter, &dd, dcb);
        while (!dctx.done) c.wgpuInstanceProcessEvents(g.instance);
        g.device = dctx.device orelse return error.NoDevice;
        g.queue = c.wgpuDeviceGetQueue(g.device);

        var caps = std.mem.zeroes(c.WGPUSurfaceCapabilities);
        _ = c.wgpuSurfaceGetCapabilities(g.surface, g.adapter, &caps);
        g.format = caps.formats[0];
        for (caps.formats[0..caps.formatCount]) |f| if (f == c.WGPUTextureFormat_BGRA8Unorm) {
            g.format = f;
        };
        g.alpha_mode = c.WGPUCompositeAlphaMode_Opaque;
        // R22: the glass copies the frame's pixels behind it into its backdrop when it can
        g.surface_copy = caps.usages & c.WGPUTextureUsage_CopySrc != 0;
        if (transparent) for (caps.alphaModes[0..caps.alphaModeCount]) |m| if (m == c.WGPUCompositeAlphaMode_Premultiplied) {
            g.alpha_mode = m;
        };
        c.wgpuSurfaceCapabilitiesFreeMembers(caps);
        g.configure(width, height);

        var ubd = std.mem.zeroes(c.WGPUBufferDescriptor);
        ubd.size = 32;
        ubd.usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst;
        g.ubo = c.wgpuDeviceCreateBuffer(g.device, &ubd);
        g.ibuf_cap = max_instances;
        var ibd = std.mem.zeroes(c.WGPUBufferDescriptor);
        ibd.size = max_instances * @sizeOf(Instance);
        ibd.usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst;
        g.ibuf = c.wgpuDeviceCreateBuffer(g.device, &ibd);

        g.atlas_view = g.texture(c.WGPUTextureFormat_R8Unorm, atlas_w, atlas_h, atlas_px, atlas_w);
        g.ramp_view = g.texture(c.WGPUTextureFormat_RGBA8Unorm, 256, ramp_rows, std.mem.sliceAsBytes(ramps), 256 * 4);

        var smp = std.mem.zeroes(c.WGPUSamplerDescriptor);
        smp.addressModeU = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeV = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeW = c.WGPUAddressMode_ClampToEdge;
        smp.magFilter = c.WGPUFilterMode_Linear;
        smp.minFilter = c.WGPUFilterMode_Linear;
        smp.mipmapFilter = c.WGPUMipmapFilterMode_Nearest;
        smp.lodMaxClamp = 32;
        smp.maxAnisotropy = 1;
        g.sampler = c.wgpuDeviceCreateSampler(g.device, &smp);

        var ents = std.mem.zeroes([10]c.WGPUBindGroupLayoutEntry);
        ents[0].binding = 0;
        ents[0].visibility = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment;
        ents[0].buffer.type = c.WGPUBufferBindingType_Uniform;
        ents[0].buffer.minBindingSize = 32;
        ents[1].binding = 1;
        ents[1].visibility = c.WGPUShaderStage_Fragment;
        ents[1].texture.sampleType = c.WGPUTextureSampleType_Float;
        ents[1].texture.viewDimension = c.WGPUTextureViewDimension_2D;
        ents[2].binding = 2;
        ents[2].visibility = c.WGPUShaderStage_Fragment;
        ents[2].sampler.type = c.WGPUSamplerBindingType_Filtering;
        for (3..5) |k| {
            ents[k].binding = @intCast(k);
            ents[k].visibility = c.WGPUShaderStage_Fragment;
            ents[k].buffer.type = c.WGPUBufferBindingType_ReadOnlyStorage;
        }
        ents[5].binding = 5;
        ents[5].visibility = c.WGPUShaderStage_Fragment;
        ents[5].texture.sampleType = c.WGPUTextureSampleType_UnfilterableFloat;
        ents[5].texture.viewDimension = c.WGPUTextureViewDimension_2D;
        ents[6].binding = 6;
        ents[6].visibility = c.WGPUShaderStage_Fragment;
        ents[6].buffer.type = c.WGPUBufferBindingType_ReadOnlyStorage;
        // R22 glass: 7 backdrop, 8 backdrop blurred (half res), 9 glass LUT
        for ([_]usize{ 7, 8 }) |k| {
            ents[k].binding = @intCast(k);
            ents[k].visibility = c.WGPUShaderStage_Fragment;
            ents[k].texture.sampleType = c.WGPUTextureSampleType_Float;
            ents[k].texture.viewDimension = c.WGPUTextureViewDimension_2D;
        }
        ents[9].binding = 9;
        ents[9].visibility = c.WGPUShaderStage_Fragment;
        ents[9].buffer.type = c.WGPUBufferBindingType_ReadOnlyStorage;
        var bgld = std.mem.zeroes(c.WGPUBindGroupLayoutDescriptor);
        bgld.entryCount = 10;
        bgld.entries = &ents;
        g.bgl = c.wgpuDeviceCreateBindGroupLayout(g.device, &bgld);
        g.plot_buf = g.storage(1 << 16);
        g.plot_cap = 1 << 16;
        const white = [4]u8{ 255, 255, 255, 255 };
        g.glass.dummy_view = g.texture(g.format, 1, 1, &white, 4);
        g.glass.lut_buf = g.storage(glass_lut.data.len * 4);
        g.glass.lut_cap = glass_lut.data.len;
        c.wgpuQueueWriteBuffer(g.queue, g.glass.lut_buf, 0, &glass_lut.data, glass_lut.data.len * 16);
        g.ensureSummaryCapacity(1 << 16, 1 << 19);

        var pld = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        pld.bindGroupLayoutCount = 1;
        pld.bindGroupLayouts = &g.bgl;
        const pl = c.wgpuDeviceCreatePipelineLayout(g.device, &pld);
        var wgsl = std.mem.zeroes(c.WGPUShaderSourceWGSL);
        wgsl.chain.sType = c.WGPUSType_ShaderSourceWGSL;
        wgsl.code = sv(@embedFile("ui.wgsl") ++ @embedFile("aero_pane.wgsl")); // + R28b prototype panes
        var smd = std.mem.zeroes(c.WGPUShaderModuleDescriptor);
        smd.nextInChain = @ptrCast(&wgsl.chain);
        const shader = c.wgpuDeviceCreateShaderModule(g.device, &smd);

        var attrs = std.mem.zeroes([7]c.WGPUVertexAttribute);
        const fmts = [7]c.WGPUVertexFormat{ c.WGPUVertexFormat_Float32x4, c.WGPUVertexFormat_Float32x4, c.WGPUVertexFormat_Float32x4, c.WGPUVertexFormat_Unorm8x4, c.WGPUVertexFormat_Uint32, c.WGPUVertexFormat_Float32, c.WGPUVertexFormat_Float32 };
        const offs = [7]u64{ 0, 16, 32, 48, 52, 56, 60 };
        for (0..7) |i| {
            attrs[i].format = fmts[i];
            attrs[i].offset = offs[i];
            attrs[i].shaderLocation = @intCast(i);
        }
        var vbl = std.mem.zeroes(c.WGPUVertexBufferLayout);
        vbl.stepMode = c.WGPUVertexStepMode_Instance;
        vbl.arrayStride = @sizeOf(Instance);
        vbl.attributeCount = 7;
        vbl.attributes = &attrs;
        var blend = std.mem.zeroes(c.WGPUBlendState);
        blend.color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha };
        blend.alpha = blend.color;
        var target = std.mem.zeroes(c.WGPUColorTargetState);
        target.format = g.format;
        target.blend = &blend;
        target.writeMask = c.WGPUColorWriteMask_All;
        var frag = std.mem.zeroes(c.WGPUFragmentState);
        frag.module = shader;
        frag.entryPoint = sv("fs");
        frag.targetCount = 1;
        frag.targets = &target;
        var rpd = std.mem.zeroes(c.WGPURenderPipelineDescriptor);
        rpd.label = sv("ui");
        rpd.layout = pl;
        rpd.vertex.module = shader;
        rpd.vertex.entryPoint = sv("vs");
        rpd.vertex.bufferCount = 1;
        rpd.vertex.buffers = &vbl;
        rpd.primitive.topology = c.WGPUPrimitiveTopology_TriangleStrip;
        rpd.primitive.frontFace = c.WGPUFrontFace_CCW;
        rpd.primitive.cullMode = c.WGPUCullMode_None;
        rpd.multisample.count = 1;
        rpd.multisample.mask = 0xffffffff;
        rpd.fragment = &frag;
        g.pipeline = c.wgpuDeviceCreateRenderPipeline(g.device, &rpd) orelse return error.NoPipeline;
        try g.initGlassPasses();
        return g;
    }

    fn texture(g: *Gpu, format: c.WGPUTextureFormat, w: u32, h: u32, data: []const u8, bpr: u32) c.WGPUTextureView {
        var td = std.mem.zeroes(c.WGPUTextureDescriptor);
        td.usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst;
        td.dimension = c.WGPUTextureDimension_2D;
        td.size = .{ .width = w, .height = h, .depthOrArrayLayers = 1 };
        td.format = format;
        td.mipLevelCount = 1;
        td.sampleCount = 1;
        const tex = c.wgpuDeviceCreateTexture(g.device, &td);
        var dst = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
        dst.texture = tex;
        dst.aspect = c.WGPUTextureAspect_All;
        var lay = std.mem.zeroes(c.WGPUTexelCopyBufferLayout);
        lay.bytesPerRow = bpr;
        lay.rowsPerImage = h;
        c.wgpuQueueWriteTexture(g.queue, &dst, data.ptr, data.len, &lay, &td.size);
        return c.wgpuTextureCreateView(tex, null);
    }

    fn storage(g: *Gpu, words: usize) c.WGPUBuffer {
        var bd = std.mem.zeroes(c.WGPUBufferDescriptor);
        bd.size = words * 4;
        bd.usage = c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_CopySrc;
        return c.wgpuDeviceCreateBuffer(g.device, &bd);
    }

    /// Grows the summary buffers (GPU-side copy of the old contents) and rebuilds the bind group.
    pub fn ensureSummaryCapacity(g: *Gpu, words: usize, spec_words: usize) void {
        if (g.bind_group != null and words <= g.summ_cap and spec_words <= g.spec_cap) return;
        const nw = @max(words, g.summ_cap * 2, 1 << 16);
        const ns = @max(spec_words, g.spec_cap * 2, 1 << 19);
        const enc = c.wgpuDeviceCreateCommandEncoder(g.device, null);
        if (words > g.summ_cap or g.summ_buf == null) {
            const b = g.storage(nw);
            if (g.summ_buf) |old| c.wgpuCommandEncoderCopyBufferToBuffer(enc, old, 0, b, 0, g.summ_cap * 4);
            g.summ_buf = b;
            g.summ_cap = nw;
        }
        if (spec_words > g.spec_cap or g.spec_buf == null) {
            const b = g.storage(ns);
            if (g.spec_buf) |old| c.wgpuCommandEncoderCopyBufferToBuffer(enc, old, 0, b, 0, g.spec_cap * 4);
            g.spec_buf = b;
            g.spec_cap = ns;
        }
        const cmd = c.wgpuCommandEncoderFinish(enc, null);
        c.wgpuQueueSubmit(g.queue, 1, &cmd);
        g.rebind();
    }

    fn rebind(g: *Gpu) void {
        g.bind_group = g.uiGroup(g.glass.dummy_view, g.glass.dummy_view);
        if (g.glass.scene_view != null) g.glass.group = g.uiGroup(g.glass.scene_view, g.glass.half_b_view);
    }

    fn lastInstances(g: *const Gpu) []const Instance {
        return g.encoding;
    }

    fn uiGroup(g: *Gpu, backdrop: c.WGPUTextureView, blurred: c.WGPUTextureView) c.WGPUBindGroup {
        var bge = std.mem.zeroes([10]c.WGPUBindGroupEntry);
        for (&bge, 0..) |*e, i| e.binding = @intCast(i);
        bge[0].buffer = g.ubo;
        bge[0].size = 32;
        bge[1].textureView = g.atlas_view;
        bge[2].sampler = g.sampler;
        bge[3].buffer = g.summ_buf;
        bge[3].size = g.summ_cap * 4;
        bge[4].buffer = g.spec_buf;
        bge[4].size = g.spec_cap * 4;
        bge[5].textureView = g.ramp_view;
        bge[6].buffer = g.plot_buf;
        bge[6].size = g.plot_cap * 4;
        bge[7].textureView = backdrop;
        bge[8].textureView = blurred;
        bge[9].buffer = g.glass.lut_buf;
        bge[9].size = g.glass.lut_cap * 16;
        var bgd = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        bgd.layout = g.bgl;
        bgd.entryCount = 10;
        bgd.entries = &bge;
        return c.wgpuDeviceCreateBindGroup(g.device, &bgd);
    }

    /// Writes summary words at word offset `at` (spectrum at `spec_at`).
    pub fn writeSummary(g: *Gpu, at: usize, words: []const u32, spec_at: usize, spectrum: []const u32) void {
        g.ensureSummaryCapacity(at + words.len, spec_at + spectrum.len);
        if (words.len > 0) c.wgpuQueueWriteBuffer(g.queue, g.summ_buf, at * 4, words.ptr, words.len * 4);
        if (spectrum.len > 0) c.wgpuQueueWriteBuffer(g.queue, g.spec_buf, spec_at * 4, spectrum.ptr, spectrum.len * 4);
    }

    /// Uploads this frame's plot samples (grows the buffer and rebinds when needed).
    pub fn writePlot(g: *Gpu, data: []const f32) void {
        if (data.len == 0) return;
        if (data.len > g.plot_cap) {
            const n = @max(data.len, g.plot_cap * 2);
            g.plot_buf = g.storage(n);
            g.plot_cap = n;
            g.rebind();
        }
        c.wgpuQueueWriteBuffer(g.queue, g.plot_buf, 0, data.ptr, data.len * 4);
    }

    pub fn configure(g: *Gpu, w: u32, h: u32) void {
        var cfg = std.mem.zeroes(c.WGPUSurfaceConfiguration);
        cfg.device = g.device;
        cfg.format = g.format;
        cfg.usage = c.WGPUTextureUsage_RenderAttachment | (if (g.surface_copy) c.WGPUTextureUsage_CopySrc else 0);
        cfg.width = w;
        cfg.height = h;
        cfg.alphaMode = g.alpha_mode;
        cfg.presentMode = c.WGPUPresentMode_Fifo;
        c.wgpuSurfaceConfigure(g.surface, &cfg);
        g.width = w;
        g.height = h;
    }

    fn encode(g: *Gpu, view: c.WGPUTextureView, instances: []const Instance, clear: [4]f64) c.WGPUCommandBuffer {
        return g.encodeSized(view, instances, clear, g.width, g.height);
    }

    fn encodeSized(g: *Gpu, view: c.WGPUTextureView, instances: []const Instance, clear: [4]f64, width: u32, height: u32) c.WGPUCommandBuffer {
        // [7]: R22 backdrop blur σ in px (the blur pass: binomial σ 1.41 half-res texels per spread)
        const uni = [8]f32{ @floatFromInt(width), @floatFromInt(height), g.ramp_rows[0], g.ramp_rows[1], g.plot_xform[0], g.plot_xform[1], g.plot_xform[2], 2.83 * g.glass.spread };
        c.wgpuQueueWriteBuffer(g.queue, g.ubo, 0, &uni, 32);
        const n = @min(instances.len, g.ibuf_cap);
        if (n > 0) c.wgpuQueueWriteBuffer(g.queue, g.ibuf, 0, instances.ptr, n * @sizeOf(Instance));
        g.encoding = instances[0..n];
        const enc = c.wgpuDeviceCreateCommandEncoder(g.device, null);
        // R22: a frame with glass draws what lies behind the first glass instance into the scene
        // texture, blurs it, blits it, then draws the rest with the backdrop bound.
        var first_glass: ?usize = null;
        for (instances[0..n], 0..) |in, i| if (draw.kindOf(in.kind) == .glass) {
            first_glass = i;
            break;
        };
        if (first_glass) |gi| return g.encodeGlass(enc, view, n, gi, clear, width, height);
        var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
        ca.view = view;
        ca.depthSlice = std.math.maxInt(u32);
        ca.loadOp = c.WGPULoadOp_Clear;
        ca.storeOp = c.WGPUStoreOp_Store;
        ca.clearValue = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
        var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
        c.wgpuRenderPassEncoderSetPipeline(pass, g.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, g.bind_group, 0, null);
        if (n > 0) {
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, g.ibuf, 0, n * @sizeOf(Instance));
            c.wgpuRenderPassEncoderDraw(pass, 4, @intCast(n), 0, 0);
        }
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
        const cmd = c.wgpuCommandEncoderFinish(enc, null);
        c.wgpuCommandEncoderRelease(enc);
        return cmd;
    }

    // ---- R22 Liquid Glass passes

    fn initGlassPasses(g: *Gpu) !void {
        var smp = std.mem.zeroes(c.WGPUSamplerDescriptor);
        smp.addressModeU = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeV = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeW = c.WGPUAddressMode_ClampToEdge;
        smp.magFilter = c.WGPUFilterMode_Linear;
        smp.minFilter = c.WGPUFilterMode_Linear;
        smp.mipmapFilter = c.WGPUMipmapFilterMode_Nearest;
        smp.lodMaxClamp = 32;
        smp.maxAnisotropy = 1;
        g.glass.lin_sampler = c.wgpuDeviceCreateSampler(g.device, &smp);

        var ents = std.mem.zeroes([3]c.WGPUBindGroupLayoutEntry);
        ents[0].binding = 0;
        ents[0].visibility = c.WGPUShaderStage_Fragment;
        ents[0].texture.sampleType = c.WGPUTextureSampleType_Float;
        ents[0].texture.viewDimension = c.WGPUTextureViewDimension_2D;
        ents[1].binding = 1;
        ents[1].visibility = c.WGPUShaderStage_Fragment;
        ents[1].sampler.type = c.WGPUSamplerBindingType_Filtering;
        ents[2].binding = 2;
        ents[2].visibility = c.WGPUShaderStage_Fragment;
        ents[2].buffer.type = c.WGPUBufferBindingType_Uniform;
        ents[2].buffer.minBindingSize = 32;
        var bgld = std.mem.zeroes(c.WGPUBindGroupLayoutDescriptor);
        bgld.entryCount = 3;
        bgld.entries = &ents;
        g.glass.pass_bgl = c.wgpuDeviceCreateBindGroupLayout(g.device, &bgld);
        var pld = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        pld.bindGroupLayoutCount = 1;
        pld.bindGroupLayouts = &g.glass.pass_bgl;
        const pl = c.wgpuDeviceCreatePipelineLayout(g.device, &pld);
        var wgsl = std.mem.zeroes(c.WGPUShaderSourceWGSL);
        wgsl.chain.sType = c.WGPUSType_ShaderSourceWGSL;
        wgsl.code = sv(@embedFile("glass.wgsl"));
        var smd = std.mem.zeroes(c.WGPUShaderModuleDescriptor);
        smd.nextInChain = @ptrCast(&wgsl.chain);
        const shader = c.wgpuDeviceCreateShaderModule(g.device, &smd);
        for ([_][]const u8{ "blit", "blur" }, 0..) |entry, k| {
            var target = std.mem.zeroes(c.WGPUColorTargetState);
            target.format = g.format;
            target.writeMask = c.WGPUColorWriteMask_All;
            var frag = std.mem.zeroes(c.WGPUFragmentState);
            frag.module = shader;
            frag.entryPoint = sv(entry);
            frag.targetCount = 1;
            frag.targets = &target;
            var rpd = std.mem.zeroes(c.WGPURenderPipelineDescriptor);
            rpd.label = sv(entry);
            rpd.layout = pl;
            rpd.vertex.module = shader;
            rpd.vertex.entryPoint = sv("tri");
            rpd.primitive.topology = c.WGPUPrimitiveTopology_TriangleList;
            rpd.primitive.cullMode = c.WGPUCullMode_None;
            rpd.multisample.count = 1;
            rpd.multisample.mask = 0xffffffff;
            rpd.fragment = &frag;
            const p = c.wgpuDeviceCreateRenderPipeline(g.device, &rpd) orelse return error.NoPipeline;
            if (k == 0) g.glass.blit_pipe = p else g.glass.blur_pipe = p;
        }
        for (&g.glass.blur_ubo) |*b| {
            var bd = std.mem.zeroes(c.WGPUBufferDescriptor);
            bd.size = 32;
            bd.usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst;
            b.* = c.wgpuDeviceCreateBuffer(g.device, &bd);
        }
    }

    fn glassTexture(g: *Gpu, w: u32, h: u32, copy: bool) struct { tex: c.WGPUTexture, view: c.WGPUTextureView } {
        var td = std.mem.zeroes(c.WGPUTextureDescriptor);
        td.usage = c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_TextureBinding | (if (copy) c.WGPUTextureUsage_CopyDst | c.WGPUTextureUsage_CopySrc else 0);
        td.dimension = c.WGPUTextureDimension_2D;
        td.size = .{ .width = @max(w, 1), .height = @max(h, 1), .depthOrArrayLayers = 1 };
        td.format = g.format;
        td.mipLevelCount = 1;
        td.sampleCount = 1;
        const tex = c.wgpuDeviceCreateTexture(g.device, &td);
        return .{ .tex = tex, .view = c.wgpuTextureCreateView(tex, null) };
    }

    fn passGroup(g: *Gpu, src: c.WGPUTextureView, ubo: c.WGPUBuffer) c.WGPUBindGroup {
        var e = std.mem.zeroes([3]c.WGPUBindGroupEntry);
        e[0].binding = 0;
        e[0].textureView = src;
        e[1].binding = 1;
        e[1].sampler = g.glass.lin_sampler;
        e[2].binding = 2;
        e[2].buffer = ubo;
        e[2].size = 32;
        var d = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        d.layout = g.glass.pass_bgl;
        d.entryCount = 3;
        d.entries = &e;
        return c.wgpuDeviceCreateBindGroup(g.device, &d);
    }

    /// (Re)creates the scene and blur targets for a `w`×`h` frame.
    fn ensureGlassTargets(g: *Gpu, w: u32, h: u32) void {
        const gl = &g.glass;
        if (gl.w == w and gl.h == h and gl.scene != null) return;
        if (gl.scene != null) {
            for ([_]c.WGPUTextureView{ gl.scene_view, gl.half_a_view, gl.half_b_view }) |v| c.wgpuTextureViewRelease(v);
            for ([_]c.WGPUTexture{ gl.scene, gl.half_a, gl.half_b }) |t| c.wgpuTextureRelease(t);
            for (gl.blur_groups) |b| c.wgpuBindGroupRelease(b);
            c.wgpuBindGroupRelease(gl.blit_group);
            if (gl.group != null) c.wgpuBindGroupRelease(gl.group);
        }
        const s = g.glassTexture(w, h, true);
        const a = g.glassTexture((w + 1) / 2, (h + 1) / 2, false);
        const b = g.glassTexture((w + 1) / 2, (h + 1) / 2, false);
        gl.* = .{
            .blit_pipe = gl.blit_pipe,
            .blur_pipe = gl.blur_pipe,
            .pass_bgl = gl.pass_bgl,
            .lin_sampler = gl.lin_sampler,
            .dummy_view = gl.dummy_view,
            .lut_buf = gl.lut_buf,
            .lut_cap = gl.lut_cap,
            .blur_ubo = gl.blur_ubo,
            .fixed_backdrop = gl.fixed_backdrop,
            .spread = gl.spread,
            .w = w,
            .h = h,
            .scene = s.tex,
            .scene_view = s.view,
            .half_a = a.tex,
            .half_a_view = a.view,
            .half_b = b.tex,
            .half_b_view = b.view,
        };
        gl.blur_groups = .{ g.passGroup(gl.scene_view, gl.blur_ubo[0]), g.passGroup(gl.half_a_view, gl.blur_ubo[1]) };
        gl.blit_group = g.passGroup(gl.scene_view, gl.blur_ubo[0]);
        gl.group = g.uiGroup(gl.scene_view, gl.half_b_view);
    }

    /// Scissor rect in px (x0, y0, x1, y1), clamped to a w×h target.
    const Scissor = struct {
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,
        fn apply(sc: Scissor, pass: c.WGPURenderPassEncoder) void {
            c.wgpuRenderPassEncoderSetScissorRect(pass, sc.x0, sc.y0, sc.x1 - sc.x0, sc.y1 - sc.y0);
        }
        fn half(sc: Scissor, w: u32, h: u32) Scissor {
            return .{ .x0 = sc.x0 / 2, .y0 = sc.y0 / 2, .x1 = @min((sc.x1 + 1) / 2, w), .y1 = @min((sc.y1 + 1) / 2, h) };
        }
    };

    /// D187: Clear panes (no frost) and text backings (their own 5-tap blur) never read the
    /// half-res blurred backdrop, so a run of only those skips both blur passes.
    fn runNeedsBlur(run: []const Instance) bool {
        for (run) |in| {
            if (in.kind & draw.pane_flag == 0) return true; // R22 glass
            const v = @as(u32, @intFromFloat(in.extra)) & 15;
            if (v != 1 and v < 5) return true; // the R28b study's frosted variants
        }
        return false;
    }

    /// Where glass instances [first..n) can sample: their rects grown by the refraction reach
    /// (the measured profile pulls up to ~52 pt) plus the backdrop blur (3σ), clamped.
    fn glassReach(instances: []const Instance, first: usize, w: u32, h: u32, grow_extra_px: f32) ?Scissor {
        var x0: f32 = 1e9;
        var y0: f32 = 1e9;
        var x1: f32 = -1e9;
        var y1: f32 = -1e9;
        for (instances[first..]) |in| {
            if (draw.kindOf(in.kind) != .glass) continue;
            const ppt = @max(in.uv[2], 0.25);
            var r = in.rect;
            var m = (56 + 3 * glass_lut.backdrop_sigma_pt) * ppt + grow_extra_px;
            if (in.kind & draw.pane_flag != 0) {
                // D187 panes reach only as far as they sample: the shape (not the shadow-padded
                // quad) plus the lens (≤ 12.8 pt; Clear has no frost); text backings blur 3 pt
                // read only their own pixels. The R28b study variants with wide frost keep R22's.
                const v = @as(u32, @intFromFloat(in.extra)) & 15;
                if (v == 1 or v >= 5) {
                    if (v == 1) {
                        const cx = in.rect[0] + in.rect[2] / 2;
                        const cy = in.rect[1] + in.rect[3] / 2;
                        r = .{ cx - in.uv[0], cy - in.uv[1], 2 * in.uv[0], 2 * in.uv[1] };
                    }
                    m = (if (v == 1) 14 * ppt else 3 * ppt) + grow_extra_px;
                }
            }
            x0 = @min(x0, r[0] - m);
            y0 = @min(y0, r[1] - m);
            x1 = @max(x1, r[0] + r[2] + m);
            y1 = @max(y1, r[1] + r[3] + m);
        }
        if (x1 < x0) return null;
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const sc: Scissor = .{
            .x0 = @intFromFloat(std.math.clamp(@floor(x0), 0, fw)),
            .y0 = @intFromFloat(std.math.clamp(@floor(y0), 0, fh)),
            .x1 = @intFromFloat(std.math.clamp(@ceil(x1), 0, fw)),
            .y1 = @intFromFloat(std.math.clamp(@ceil(y1), 0, fh)),
        };
        if (sc.x1 <= sc.x0 or sc.y1 <= sc.y0) return null;
        return sc;
    }

    /// One reach rect per glass instance (up to `max_regions`; more → their union), so the scene
    /// redraw and the blurs cost in proportion to the glass's area, not its spread.
    const max_regions = 16;
    const Regions = struct { r: [max_regions]Scissor = undefined, n: usize = 0 };
    fn glassRegions(instances: []const Instance, first: usize, w: u32, h: u32, grow_extra_px: f32) Regions {
        var out: Regions = .{};
        var count: usize = 0;
        for (instances[first..]) |in| {
            if (draw.kindOf(in.kind) == .glass) count += 1;
        }
        if (count > max_regions) {
            if (glassReach(instances, first, w, h, grow_extra_px)) |u| {
                out.r[0] = u;
                out.n = 1;
            }
            return out;
        }
        for (instances[first..], first..) |in, i| {
            if (draw.kindOf(in.kind) != .glass) continue;
            if (glassReach(instances[i .. i + 1], 0, w, h, grow_extra_px)) |r| {
                // D187: text backings lie inside their pane's region: don't blur them twice
                var inside = false;
                for (out.r[0..out.n]) |o| if (r.x0 >= o.x0 and r.y0 >= o.y0 and r.x1 <= o.x1 and r.y1 <= o.y1) {
                    inside = true;
                };
                if (inside) continue;
                out.r[out.n] = r;
                out.n += 1;
            }
        }
        return out;
    }

    fn regionPass(enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, pipe: c.WGPURenderPipeline, group: c.WGPUBindGroup, regs: Regions, halve: ?[2]u32) void {
        var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
        ca.view = target;
        ca.depthSlice = std.math.maxInt(u32);
        ca.loadOp = c.WGPULoadOp_Clear;
        ca.storeOp = c.WGPUStoreOp_Store;
        var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
        c.wgpuRenderPassEncoderSetPipeline(pass, pipe);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        for (regs.r[0..regs.n]) |r| {
            (if (halve) |hv| r.half(hv[0], hv[1]) else r).apply(pass);
            c.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        }
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    fn sceneRegionsPass(g: *Gpu, enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, clear: [4]f64, count: usize, regs: Regions) void {
        var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
        ca.view = target;
        ca.depthSlice = std.math.maxInt(u32);
        ca.loadOp = c.WGPULoadOp_Clear;
        ca.storeOp = c.WGPUStoreOp_Store;
        ca.clearValue = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
        var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
        c.wgpuRenderPassEncoderSetPipeline(pass, g.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, g.bind_group, 0, null);
        if (count > 0) {
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, g.ibuf, 0, count * @sizeOf(Instance));
            for (regs.r[0..regs.n]) |r| {
                r.apply(pass);
                c.wgpuRenderPassEncoderDraw(pass, 4, @intCast(count), 0, 0);
            }
        }
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    fn fullscreenPass(enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, pipe: c.WGPURenderPipeline, group: c.WGPUBindGroup) void {
        scissoredPass(enc, target, pipe, group, null);
    }

    fn scissoredPass(enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, pipe: c.WGPURenderPipeline, group: c.WGPUBindGroup, sc: ?Scissor) void {
        var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
        ca.view = target;
        ca.depthSlice = std.math.maxInt(u32);
        ca.loadOp = c.WGPULoadOp_Clear;
        ca.storeOp = c.WGPUStoreOp_Store;
        var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
        c.wgpuRenderPassEncoderSetPipeline(pass, pipe);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        if (sc) |r| r.apply(pass);
        c.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    fn uiPass(g: *Gpu, enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, load: bool, clear: [4]f64, group: c.WGPUBindGroup, first: usize, count: usize) void {
        g.uiPassScissored(enc, target, load, clear, group, first, count, null);
    }

    fn uiPassScissored(g: *Gpu, enc: c.WGPUCommandEncoder, target: c.WGPUTextureView, load: bool, clear: [4]f64, group: c.WGPUBindGroup, first: usize, count: usize, sc: ?Scissor) void {
        var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
        ca.view = target;
        ca.depthSlice = std.math.maxInt(u32);
        ca.loadOp = if (load) c.WGPULoadOp_Load else c.WGPULoadOp_Clear;
        ca.storeOp = c.WGPUStoreOp_Store;
        ca.clearValue = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
        var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
        rp.colorAttachmentCount = 1;
        rp.colorAttachments = &ca;
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
        c.wgpuRenderPassEncoderSetPipeline(pass, g.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        if (sc) |r| r.apply(pass);
        if (count > 0) {
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, g.ibuf, 0, (first + count) * @sizeOf(Instance));
            c.wgpuRenderPassEncoderDraw(pass, 4, @intCast(count), 0, @intCast(first));
        }
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    /// The instances before the first glass go straight into the frame (as without glass) and,
    /// inside the glass's reach only (scissor), into the scene texture; that region is blurred at
    /// half resolution; then the rest of the list draws with the backdrop bound. Glass instances
    /// later in the list see the same backdrop. (Fixed-backdrop evaluation: the uploaded scene is
    /// blitted into the frame instead.)
    fn encodeGlass(g: *Gpu, enc: c.WGPUCommandEncoder, view: c.WGPUTextureView, n: usize, gi: usize, clear: [4]f64, width: u32, height: u32) c.WGPUCommandBuffer {
        g.ensureGlassTargets(width, height);
        const gl = &g.glass;
        const hwu = (width + 1) / 2;
        const hhu = (height + 1) / 2;
        // blur taps reach 3.23·spread half-res texels each way, twice (h then v)
        const blur_reach: f32 = 2 * 3.3 * gl.spread * 2;
        const instances = g.lastInstances();
        const hw: f32 = @floatFromInt(hwu);
        const hh: f32 = @floatFromInt(hhu);
        const us = [2][8]f32{
            .{ 1, 0, hw, hh, gl.spread, 0, 0, 0 },
            .{ 0, 1, hw, hh, gl.spread, 0, 0, 0 },
        };
        for (gl.blur_ubo, 0..) |b, k| c.wgpuQueueWriteBuffer(g.queue, b, 0, &us[k], 32);
        const hv = [2]u32{ hwu, hhu };
        if (gl.fixed_backdrop) {
            // evaluation: one backdrop (the uploaded frame) for every glass
            const regs = glassRegions(instances, gi, width, height, 0);
            const scene_regs = glassRegions(instances, gi, width, height, blur_reach);
            fullscreenPass(enc, view, gl.blit_pipe, gl.blit_group);
            regionPass(enc, gl.half_a_view, gl.blur_pipe, gl.blur_groups[0], scene_regs, hv);
            regionPass(enc, gl.half_b_view, gl.blur_pipe, gl.blur_groups[1], regs, hv);
            g.uiPass(enc, view, true, clear, gl.group, gi, n - gi);
        } else {
            // D109: glass in runs. Each run of consecutive glass instances refracts everything drawn
            // before it, earlier glass included (two switches in a bar: the second knob sees its
            // own track). Draw up to the run, copy the run's reach as its backdrop, blur, draw it.
            var start: usize = 0;
            var run = gi;
            var first = true;
            while (run < n) {
                var re = run;
                while (re < n and draw.kindOf(instances[re].kind) == .glass) re += 1;
                const regs = glassRegions(instances[0..re], run, width, height, 0);
                const blur = runNeedsBlur(instances[run..re]);
                const scene_regs = if (blur) glassRegions(instances[0..re], run, width, height, blur_reach) else regs;
                g.uiPass(enc, view, !first, clear, g.bind_group, start, run - start);
                if (g.encoding_tex) |frame_tex| {
                    for (scene_regs.r[0..scene_regs.n]) |r| {
                        var src = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
                        src.texture = frame_tex;
                        src.aspect = c.WGPUTextureAspect_All;
                        src.origin = .{ .x = r.x0, .y = r.y0, .z = 0 };
                        var dst = src;
                        dst.texture = gl.scene;
                        const ext = c.WGPUExtent3D{ .width = r.x1 - r.x0, .height = r.y1 - r.y0, .depthOrArrayLayers = 1 };
                        c.wgpuCommandEncoderCopyTextureToTexture(enc, &src, &dst, &ext);
                    }
                } else {
                    // not copyable: draw the scene once more, into the backdrop, inside the run's
                    // reach (earlier glass is drawn there without its own backdrop)
                    const u = glassReach(instances[0..re], run, width, height, if (blur) blur_reach else 0) orelse Scissor{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
                    g.uiPassScissored(enc, gl.scene_view, false, clear, g.bind_group, 0, run, u);
                }
                if (blur) {
                    regionPass(enc, gl.half_a_view, gl.blur_pipe, gl.blur_groups[0], scene_regs, hv);
                    regionPass(enc, gl.half_b_view, gl.blur_pipe, gl.blur_groups[1], regs, hv);
                }
                g.uiPass(enc, view, true, clear, gl.group, run, re - run);
                first = false;
                start = re;
                run = re;
                while (run < n and draw.kindOf(instances[run].kind) != .glass) run += 1;
            }
            if (start < n) g.uiPass(enc, view, true, clear, g.bind_group, start, n - start);
        }
        const cmd = c.wgpuCommandEncoderFinish(enc, null);
        c.wgpuCommandEncoderRelease(enc);
        return cmd;
    }

    /// Test / evaluation hook: uses `rgba` (straight RGBA8, `w`×`h` = the frame) as the scene behind
    /// the glass instead of drawing the instances before the first glass (null restores that).
    pub fn setFixedBackdrop(g: *Gpu, rgba: ?[]const u8, w: u32, h: u32) void {
        const px = rgba orelse {
            g.glass.fixed_backdrop = false;
            return;
        };
        g.ensureGlassTargets(w, h);
        const bgra = g.format == c.WGPUTextureFormat_BGRA8Unorm or g.format == c.WGPUTextureFormat_BGRA8UnormSrgb;
        const conv = std.heap.page_allocator.alloc(u8, px.len) catch return;
        defer std.heap.page_allocator.free(conv);
        var i: usize = 0;
        while (i < px.len) : (i += 4) conv[i..][0..4].* = if (bgra) .{ px[i + 2], px[i + 1], px[i], px[i + 3] } else px[i..][0..4].*;
        var dst = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
        dst.texture = g.glass.scene;
        dst.aspect = c.WGPUTextureAspect_All;
        var lay = std.mem.zeroes(c.WGPUTexelCopyBufferLayout);
        lay.bytesPerRow = w * 4;
        lay.rowsPerImage = h;
        const ext = c.WGPUExtent3D{ .width = w, .height = h, .depthOrArrayLayers = 1 };
        c.wgpuQueueWriteTexture(g.queue, &dst, conv.ptr, conv.len, &lay, &ext);
        g.glass.fixed_backdrop = true;
    }

    /// Sizes the backdrop blur for `px_per_pt` (the frost of the frostiest glass profile).
    pub fn setGlassScale(g: *Gpu, px_per_pt: f32) void {
        g.glass.spread = glass_lut.backdrop_sigma_pt * px_per_pt / 2.83;
    }

    /// Replaces the glass LUT (profiles measured by R22; `glass.zig` builds them).
    pub fn writeGlassLut(g: *Gpu, data: []const [4]f32) void {
        if (data.len > g.glass.lut_cap) {
            g.glass.lut_buf = g.storage(data.len * 4);
            g.glass.lut_cap = data.len;
            g.rebind();
        }
        c.wgpuQueueWriteBuffer(g.queue, g.glass.lut_buf, 0, data.ptr, data.len * 16);
    }

    // ---- D68: more surfaces on the same device (detached area windows share the pipeline,
    // atlas and waveform buffers; each has its own swap chain).
    pub const Surface = struct { surface: c.WGPUSurface, width: u32 = 0, height: u32 = 0 };

    pub fn createSurface(g: *Gpu, src: SurfaceSource, width: u32, height: u32) !Surface {
        var s = Surface{ .surface = makeSurface(g.instance, src) orelse return error.NoSurface };
        g.configureSurface(&s, width, height);
        return s;
    }

    pub fn configureSurface(g: *Gpu, s: *Surface, w: u32, h: u32) void {
        var cfg = std.mem.zeroes(c.WGPUSurfaceConfiguration);
        cfg.device = g.device;
        cfg.format = g.format;
        cfg.usage = c.WGPUTextureUsage_RenderAttachment;
        cfg.width = @max(1, w);
        cfg.height = @max(1, h);
        cfg.alphaMode = c.WGPUCompositeAlphaMode_Opaque;
        cfg.presentMode = c.WGPUPresentMode_Fifo;
        c.wgpuSurfaceConfigure(s.surface, &cfg);
        s.width = @max(1, w);
        s.height = @max(1, h);
    }

    pub fn releaseSurface(_: *Gpu, s: *Surface) void {
        c.wgpuSurfaceUnconfigure(s.surface);
        c.wgpuSurfaceRelease(s.surface);
        s.surface = null;
    }

    /// Draw `instances` (already in that window's coordinates) into `s` and present.
    pub fn renderTo(g: *Gpu, s: *Surface, instances: []const Instance, clear: [4]f64) bool {
        var st = std.mem.zeroes(c.WGPUSurfaceTexture);
        c.wgpuSurfaceGetCurrentTexture(s.surface, &st);
        if (st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
            if (st.texture != null) c.wgpuTextureRelease(st.texture);
            g.configureSurface(s, s.width, s.height);
            return false;
        }
        const view = c.wgpuTextureCreateView(st.texture, null);
        const cmd = g.encodeSized(view, instances, clear, s.width, s.height);
        c.wgpuQueueSubmit(g.queue, 1, &cmd);
        _ = c.wgpuSurfacePresent(s.surface);
        c.wgpuCommandBufferRelease(cmd);
        c.wgpuTextureViewRelease(view);
        c.wgpuTextureRelease(st.texture);
        return true;
    }

    /// Acquire, draw, present.
    pub fn render(g: *Gpu, instances: []const Instance, clear: [4]f64) FrameTimes {
        var t = FrameTimes{};
        const t0 = nowNs();
        var st = std.mem.zeroes(c.WGPUSurfaceTexture);
        c.wgpuSurfaceGetCurrentTexture(g.surface, &st);
        const t1 = nowNs();
        t.acquire_ns = t1 - t0;
        if (st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
            if (st.texture != null) c.wgpuTextureRelease(st.texture);
            g.configure(g.width, g.height);
            return t;
        }
        const view = c.wgpuTextureCreateView(st.texture, null);
        g.encoding_tex = if (g.surface_copy) st.texture else null;
        defer g.encoding_tex = null;
        const cmd = g.encode(view, instances, clear);
        const t2 = nowNs();
        t.encode_ns = t2 - t1;
        c.wgpuQueueSubmit(g.queue, 1, &cmd);
        const t3 = nowNs();
        t.submit_ns = t3 - t2;
        _ = c.wgpuSurfacePresent(g.surface);
        t.present_ns = nowNs() - t3;
        c.wgpuCommandBufferRelease(cmd);
        c.wgpuTextureViewRelease(view);
        c.wgpuTextureRelease(st.texture);
        c.wgpuInstanceProcessEvents(g.instance);
        t.ok = true;
        return t;
    }

    fn waitIdle(g: *Gpu) void {
        const W = struct {
            done: bool = false,
            fn cb(_: c.WGPUQueueWorkDoneStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const s: *@This() = @ptrCast(@alignCast(ud1));
                s.done = true;
            }
        };
        var w = W{};
        var info = std.mem.zeroes(c.WGPUQueueWorkDoneCallbackInfo);
        info.mode = c.WGPUCallbackMode_AllowProcessEvents;
        info.callback = W.cb;
        info.userdata1 = &w;
        _ = c.wgpuQueueOnSubmittedWorkDone(g.queue, info);
        while (!w.done) g.pumpWait();
    }

    fn offscreenTarget(g: *Gpu, copy: bool) struct { tex: c.WGPUTexture, view: c.WGPUTextureView } {
        var td = std.mem.zeroes(c.WGPUTextureDescriptor);
        td.usage = c.WGPUTextureUsage_RenderAttachment | (if (copy) c.WGPUTextureUsage_CopySrc else 0);
        td.dimension = c.WGPUTextureDimension_2D;
        td.size = .{ .width = g.width, .height = g.height, .depthOrArrayLayers = 1 };
        td.format = g.format;
        td.mipLevelCount = 1;
        td.sampleCount = 1;
        const tex = c.wgpuDeviceCreateTexture(g.device, &td);
        return .{ .tex = tex, .view = c.wgpuTextureCreateView(tex, null) };
    }

    /// Renders `instances` (the last presented draw list) offscreen and reads it back as RGBA.
    /// `crop` in physical px (x, y, w, h); null = whole frame.
    pub fn readback(g: *Gpu, gpa: std.mem.Allocator, instances: []const Instance, clear: [4]f64, crop: ?[4]u32) !struct { rgba: []u8, w: u32, h: u32 } {
        const tgt = g.offscreenTarget(true);
        defer {
            c.wgpuTextureViewRelease(tgt.view);
            c.wgpuTextureRelease(tgt.tex);
        }
        var cr = crop orelse [4]u32{ 0, 0, g.width, g.height };
        cr[0] = @min(cr[0], g.width - 1);
        cr[1] = @min(cr[1], g.height - 1);
        cr[2] = @max(1, @min(cr[2], g.width - cr[0]));
        cr[3] = @max(1, @min(cr[3], g.height - cr[1]));
        const bpr: u32 = (cr[2] * 4 + 255) & ~@as(u32, 255);
        var bd = std.mem.zeroes(c.WGPUBufferDescriptor);
        bd.size = @as(u64, bpr) * cr[3];
        bd.usage = c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_MapRead;
        const buf = c.wgpuDeviceCreateBuffer(g.device, &bd);
        defer c.wgpuBufferRelease(buf);
        g.encoding_tex = tgt.tex;
        const cmd = g.encode(tgt.view, instances, clear);
        g.encoding_tex = null;
        const enc = c.wgpuDeviceCreateCommandEncoder(g.device, null);
        var src = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
        src.texture = tgt.tex;
        src.aspect = c.WGPUTextureAspect_All;
        src.origin = .{ .x = cr[0], .y = cr[1], .z = 0 };
        var dst = std.mem.zeroes(c.WGPUTexelCopyBufferInfo);
        dst.buffer = buf;
        dst.layout.bytesPerRow = bpr;
        dst.layout.rowsPerImage = cr[3];
        const ext = c.WGPUExtent3D{ .width = cr[2], .height = cr[3], .depthOrArrayLayers = 1 };
        c.wgpuCommandEncoderCopyTextureToBuffer(enc, &src, &dst, &ext);
        const cmd2 = c.wgpuCommandEncoderFinish(enc, null);
        c.wgpuCommandEncoderRelease(enc);
        const cmds = [2]c.WGPUCommandBuffer{ cmd, cmd2 };
        c.wgpuQueueSubmit(g.queue, 2, &cmds);
        c.wgpuCommandBufferRelease(cmd);
        c.wgpuCommandBufferRelease(cmd2);
        const M = struct {
            done: bool = false,
            ok: bool = false,
            fn cb(status: c.WGPUMapAsyncStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const s: *@This() = @ptrCast(@alignCast(ud1));
                s.ok = status == c.WGPUMapAsyncStatus_Success;
                s.done = true;
            }
        };
        var m = M{};
        var mcb = std.mem.zeroes(c.WGPUBufferMapCallbackInfo);
        mcb.mode = c.WGPUCallbackMode_AllowProcessEvents;
        mcb.callback = M.cb;
        mcb.userdata1 = &m;
        const size: usize = @as(usize, bpr) * cr[3];
        _ = c.wgpuBufferMapAsync(buf, c.WGPUMapMode_Read, 0, size, mcb);
        while (!m.done) g.pumpWait();
        if (!m.ok) return error.MapFailed;
        const p: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buf, 0, size));
        const out = try gpa.alloc(u8, cr[2] * cr[3] * 4);
        const bgra = g.format == c.WGPUTextureFormat_BGRA8Unorm or g.format == c.WGPUTextureFormat_BGRA8UnormSrgb;
        for (0..cr[3]) |y| for (0..cr[2]) |x| {
            const s = p[y * bpr + x * 4 ..][0..4];
            out[(y * cr[2] + x) * 4 ..][0..4].* = if (bgra) .{ s[2], s[1], s[0], s[3] } else s.*;
        };
        c.wgpuBufferUnmap(buf);
        return .{ .rgba = out, .w = cr[2], .h = cr[3] };
    }

    /// GPU cost without the compositor: the same frame `n` times offscreen (R4 method).
    pub fn offscreenBench(g: *Gpu, instances: []const Instance, n: u32) f64 {
        const tgt = g.offscreenTarget(true);
        g.encoding_tex = tgt.tex;
        defer g.encoding_tex = null;
        defer {
            c.wgpuTextureViewRelease(tgt.view);
            c.wgpuTextureRelease(tgt.tex);
        }
        var t0: u64 = 0;
        for (0..n + 10) |i| {
            if (i == 10) {
                g.waitIdle();
                t0 = nowNs();
            }
            const cmd = g.encode(tgt.view, instances, .{ 0, 0, 0, 1 });
            c.wgpuQueueSubmit(g.queue, 1, &cmd);
            c.wgpuCommandBufferRelease(cmd);
            c.wgpuInstanceProcessEvents(g.instance);
        }
        g.waitIdle();
        return @as(f64, @floatFromInt(nowNs() - t0)) / 1e6 / @as(f64, @floatFromInt(n));
    }
};
