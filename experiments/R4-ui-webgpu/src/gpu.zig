//! WebGPU renderer written once against the standard webgpu.h. The same file builds with
//! wgpu-native or Dawn (-Dbackend=...); the only backend-specific line is how we pump events.
const std = @import("std");
const cz = @import("c.zig");
const c = cz.c;

pub const Instance = extern struct {
    rect: [4]f32,
    uv: [4]f32,
    clip: [4]f32,
    color: u32,
    kind: u32,
    radius: f32,
    extra: f32 = 0, // audio clips: waveform alpha
};
comptime {
    std.debug.assert(@sizeOf(Instance) == 64);
}

fn sv(s: []const u8) c.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}
fn svSlice(s: c.WGPUStringView) []const u8 {
    if (s.data == null) return "";
    const len = if (s.length == std.math.maxInt(usize)) std.mem.len(@as([*:0]const u8, @ptrCast(s.data))) else s.length;
    return @as([*]const u8, @ptrCast(s.data))[0..len];
}

pub const PresentMode = enum { fifo, immediate, mailbox };

pub const Gpu = struct {
    instance: c.WGPUInstance,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    surface: c.WGPUSurface,
    format: c.WGPUTextureFormat,
    alpha_mode: c.WGPUCompositeAlphaMode,
    present_mode: c.WGPUPresentMode,
    usage: c.WGPUTextureUsage,
    can_copy_src: bool,
    width: u32 = 0,
    height: u32 = 0,
    pipeline: c.WGPURenderPipeline,
    bind_group: c.WGPUBindGroup,
    ubo: c.WGPUBuffer,
    ibuf: c.WGPUBuffer,
    ibuf_cap: usize,
    /// uniform .zw: ramp LUT rows for rainbow / spectrogram
    ramp_rows: [2]f32 = .{ 0, 1 },
    spectral_bytes: usize = 0,
    adapter_name: [128]u8 = undefined,
    adapter_name_len: usize = 0,
    backend_desc: []const u8 = "",
    present_modes_supported: [8]c.WGPUPresentMode = undefined,
    present_modes_count: usize = 0,
    alpha_modes_supported: [8]c.WGPUCompositeAlphaMode = undefined,
    alpha_modes_count: usize = 0,

    pub fn pump(self: *Gpu) void {
        switch (cz.backend) {
            .dawn => c.wgpuInstanceProcessEvents(self.instance),
            .wgpu => _ = c.wgpuDevicePoll(self.device, 0, null),
        }
    }
    fn pumpWait(self: *Gpu) void {
        switch (cz.backend) {
            .dawn => c.wgpuInstanceProcessEvents(self.instance),
            .wgpu => _ = c.wgpuDevicePoll(self.device, 1, null),
        }
    }

    pub fn adapterName(self: *const Gpu) []const u8 {
        return self.adapter_name[0..self.adapter_name_len];
    }

    pub fn init(metal_layer: ?*anyopaque, width: u32, height: u32, want_present: PresentMode, transparent: bool, atlas_px: []const u8, atlas_w: u32, atlas_h: u32, max_instances: usize, summary: []const u32, spectrum: []const u32, ramps: []const u32, ramp_rows: u32) !Gpu {
        var g: Gpu = undefined;
        g.ramp_rows = .{ 0, 1 };
        g.instance = c.wgpuCreateInstance(null) orelse return error.NoInstance;

        // --- surface from the CAMetalLayer that Zig's NSView hosts
        var src = std.mem.zeroes(c.WGPUSurfaceSourceMetalLayer);
        src.chain.sType = c.WGPUSType_SurfaceSourceMetalLayer;
        src.layer = metal_layer;
        var sd = std.mem.zeroes(c.WGPUSurfaceDescriptor);
        sd.nextInChain = @ptrCast(&src.chain);
        sd.label = sv("r4-surface");
        g.surface = c.wgpuInstanceCreateSurface(g.instance, &sd) orelse return error.NoSurface;

        // --- adapter
        const AdapterCtx = struct {
            adapter: c.WGPUAdapter = null,
            done: bool = false,
            fn cb(status: c.WGPURequestAdapterStatus, adapter: c.WGPUAdapter, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const self: *@This() = @ptrCast(@alignCast(ud1));
                if (status != c.WGPURequestAdapterStatus_Success) std.debug.print("adapter error: {s}\n", .{svSlice(message)});
                self.adapter = adapter;
                self.done = true;
            }
        };
        var actx = AdapterCtx{};
        var aopts = std.mem.zeroes(c.WGPURequestAdapterOptions);
        aopts.featureLevel = c.WGPUFeatureLevel_Core;
        aopts.powerPreference = c.WGPUPowerPreference_HighPerformance;
        aopts.compatibleSurface = g.surface;
        aopts.backendType = c.WGPUBackendType_Metal;
        var acb = std.mem.zeroes(c.WGPURequestAdapterCallbackInfo);
        acb.mode = c.WGPUCallbackMode_AllowProcessEvents;
        acb.callback = AdapterCtx.cb;
        acb.userdata1 = &actx;
        _ = c.wgpuInstanceRequestAdapter(g.instance, &aopts, acb);
        while (!actx.done) c.wgpuInstanceProcessEvents(g.instance);
        g.adapter = actx.adapter orelse return error.NoAdapter;

        var info = std.mem.zeroes(c.WGPUAdapterInfo);
        _ = c.wgpuAdapterGetInfo(g.adapter, &info);
        const dn = svSlice(info.device);
        g.adapter_name_len = @min(dn.len, g.adapter_name.len);
        @memcpy(g.adapter_name[0..g.adapter_name_len], dn[0..g.adapter_name_len]);
        g.backend_desc = if (info.backendType == c.WGPUBackendType_Metal) "Metal" else "other";
        c.wgpuAdapterInfoFreeMembers(info);

        // --- device
        const DeviceCtx = struct {
            device: c.WGPUDevice = null,
            done: bool = false,
            fn cb(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const self: *@This() = @ptrCast(@alignCast(ud1));
                if (status != c.WGPURequestDeviceStatus_Success) std.debug.print("device error: {s}\n", .{svSlice(message)});
                self.device = device;
                self.done = true;
            }
            fn onError(_: [*c]const c.WGPUDevice, kind: c.WGPUErrorType, message: c.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                std.debug.print("WebGPU error {d}: {s}\n", .{ kind, svSlice(message) });
            }
            fn onLost(_: [*c]const c.WGPUDevice, reason: c.WGPUDeviceLostReason, message: c.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (reason != c.WGPUDeviceLostReason_Destroyed) std.debug.print("device lost {d}: {s}\n", .{ reason, svSlice(message) });
            }
        };
        var dctx = DeviceCtx{};
        var dd = std.mem.zeroes(c.WGPUDeviceDescriptor);
        dd.label = sv("r4-device");
        dd.uncapturedErrorCallbackInfo.callback = DeviceCtx.onError;
        dd.deviceLostCallbackInfo.mode = c.WGPUCallbackMode_AllowProcessEvents;
        dd.deviceLostCallbackInfo.callback = DeviceCtx.onLost;
        var dcb = std.mem.zeroes(c.WGPURequestDeviceCallbackInfo);
        dcb.mode = c.WGPUCallbackMode_AllowProcessEvents;
        dcb.callback = DeviceCtx.cb;
        dcb.userdata1 = &dctx;
        _ = c.wgpuAdapterRequestDevice(g.adapter, &dd, dcb);
        while (!dctx.done) c.wgpuInstanceProcessEvents(g.instance);
        g.device = dctx.device orelse return error.NoDevice;
        g.queue = c.wgpuDeviceGetQueue(g.device);

        // --- surface capabilities
        var caps = std.mem.zeroes(c.WGPUSurfaceCapabilities);
        _ = c.wgpuSurfaceGetCapabilities(g.surface, g.adapter, &caps);
        g.format = caps.formats[0];
        for (caps.formats[0..caps.formatCount]) |f| {
            if (f == c.WGPUTextureFormat_BGRA8Unorm) g.format = f;
        }
        g.present_modes_count = @min(caps.presentModeCount, 8);
        for (0..g.present_modes_count) |i| g.present_modes_supported[i] = caps.presentModes[i];
        g.alpha_modes_count = @min(caps.alphaModeCount, 8);
        for (0..g.alpha_modes_count) |i| g.alpha_modes_supported[i] = caps.alphaModes[i];
        const want: c.WGPUPresentMode = switch (want_present) {
            .fifo => c.WGPUPresentMode_Fifo,
            .immediate => c.WGPUPresentMode_Immediate,
            .mailbox => c.WGPUPresentMode_Mailbox,
        };
        g.present_mode = c.WGPUPresentMode_Fifo;
        for (g.present_modes_supported[0..g.present_modes_count]) |m| {
            if (m == want) g.present_mode = want;
        }
        g.alpha_mode = c.WGPUCompositeAlphaMode_Opaque;
        if (transparent) {
            // Dawn/Metal: Opaque+Premultiplied. wgpu-native v29/Metal: Opaque+Unpremultiplied only.
            // Our shader writes premultiplied colour; under Unpremultiplied the compositor multiplies
            // again, so translucent areas come out darker (needs an un-premultiply pass to be exact).
            for (g.alpha_modes_supported[0..g.alpha_modes_count]) |m| {
                if (m == c.WGPUCompositeAlphaMode_Unpremultiplied and g.alpha_mode == c.WGPUCompositeAlphaMode_Opaque) g.alpha_mode = m;
            }
            for (g.alpha_modes_supported[0..g.alpha_modes_count]) |m| {
                if (m == c.WGPUCompositeAlphaMode_Premultiplied) g.alpha_mode = m;
            }
        }
        g.can_copy_src = (caps.usages & c.WGPUTextureUsage_CopySrc) != 0;
        g.usage = c.WGPUTextureUsage_RenderAttachment | (if (g.can_copy_src) c.WGPUTextureUsage_CopySrc else 0);
        c.wgpuSurfaceCapabilitiesFreeMembers(caps);
        g.configure(width, height);

        // --- resources
        var ubd = std.mem.zeroes(c.WGPUBufferDescriptor);
        ubd.size = 16;
        ubd.usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst;
        g.ubo = c.wgpuDeviceCreateBuffer(g.device, &ubd);
        g.ibuf_cap = max_instances;
        var ibd = std.mem.zeroes(c.WGPUBufferDescriptor);
        ibd.size = max_instances * @sizeOf(Instance);
        ibd.usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst;
        g.ibuf = c.wgpuDeviceCreateBuffer(g.device, &ibd);

        var td = std.mem.zeroes(c.WGPUTextureDescriptor);
        td.usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst;
        td.dimension = c.WGPUTextureDimension_2D;
        td.size = .{ .width = atlas_w, .height = atlas_h, .depthOrArrayLayers = 1 };
        td.format = c.WGPUTextureFormat_R8Unorm;
        td.mipLevelCount = 1;
        td.sampleCount = 1;
        const atlas = c.wgpuDeviceCreateTexture(g.device, &td);
        var dst = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
        dst.texture = atlas;
        dst.aspect = c.WGPUTextureAspect_All;
        var layout = std.mem.zeroes(c.WGPUTexelCopyBufferLayout);
        layout.bytesPerRow = atlas_w;
        layout.rowsPerImage = atlas_h;
        c.wgpuQueueWriteTexture(g.queue, &dst, atlas_px.ptr, atlas_px.len, &layout, &td.size);
        const atlas_view = c.wgpuTextureCreateView(atlas, null);

        var smp = std.mem.zeroes(c.WGPUSamplerDescriptor);
        smp.addressModeU = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeV = c.WGPUAddressMode_ClampToEdge;
        smp.addressModeW = c.WGPUAddressMode_ClampToEdge;
        smp.magFilter = c.WGPUFilterMode_Linear;
        smp.minFilter = c.WGPUFilterMode_Linear;
        smp.mipmapFilter = c.WGPUMipmapFilterMode_Nearest;
        smp.lodMaxClamp = 32;
        smp.maxAnisotropy = 1;
        const sampler = c.wgpuDeviceCreateSampler(g.device, &smp);

        // D49 spectral data: read-only storage buffers + ramp LUT texture (256 × rows, RGBA8)
        const mkStorage = struct {
            fn f(dev: c.WGPUDevice, q: c.WGPUQueue, data: []const u32) c.WGPUBuffer {
                var bd = std.mem.zeroes(c.WGPUBufferDescriptor);
                bd.size = @max(16, data.len * 4);
                bd.usage = c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_CopyDst;
                const b = c.wgpuDeviceCreateBuffer(dev, &bd);
                if (data.len > 0) c.wgpuQueueWriteBuffer(q, b, 0, data.ptr, data.len * 4);
                return b;
            }
        };
        const summ_buf = mkStorage.f(g.device, g.queue, summary);
        const spec_buf = mkStorage.f(g.device, g.queue, spectrum);
        var rtd = std.mem.zeroes(c.WGPUTextureDescriptor);
        rtd.usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst;
        rtd.dimension = c.WGPUTextureDimension_2D;
        rtd.size = .{ .width = 256, .height = ramp_rows, .depthOrArrayLayers = 1 };
        rtd.format = c.WGPUTextureFormat_RGBA8Unorm;
        rtd.mipLevelCount = 1;
        rtd.sampleCount = 1;
        const ramp_tex = c.wgpuDeviceCreateTexture(g.device, &rtd);
        var rdst = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
        rdst.texture = ramp_tex;
        rdst.aspect = c.WGPUTextureAspect_All;
        var rlay = std.mem.zeroes(c.WGPUTexelCopyBufferLayout);
        rlay.bytesPerRow = 256 * 4;
        rlay.rowsPerImage = ramp_rows;
        c.wgpuQueueWriteTexture(g.queue, &rdst, ramps.ptr, ramps.len * 4, &rlay, &rtd.size);
        const ramp_view = c.wgpuTextureCreateView(ramp_tex, null);
        g.spectral_bytes = @max(16, summary.len * 4) + @max(16, spectrum.len * 4) + 256 * 4 * ramp_rows;

        var ents = std.mem.zeroes([6]c.WGPUBindGroupLayoutEntry);
        ents[0].binding = 0;
        ents[0].visibility = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment;
        ents[0].buffer.type = c.WGPUBufferBindingType_Uniform;
        ents[0].buffer.minBindingSize = 16;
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
        var bgld = std.mem.zeroes(c.WGPUBindGroupLayoutDescriptor);
        bgld.entryCount = 6;
        bgld.entries = &ents;
        const bgl = c.wgpuDeviceCreateBindGroupLayout(g.device, &bgld);

        var bge = std.mem.zeroes([6]c.WGPUBindGroupEntry);
        bge[0].binding = 0;
        bge[0].buffer = g.ubo;
        bge[0].size = 16;
        bge[1].binding = 1;
        bge[1].textureView = atlas_view;
        bge[2].binding = 2;
        bge[2].sampler = sampler;
        bge[3].binding = 3;
        bge[3].buffer = summ_buf;
        bge[3].size = @max(16, summary.len * 4);
        bge[4].binding = 4;
        bge[4].buffer = spec_buf;
        bge[4].size = @max(16, spectrum.len * 4);
        bge[5].binding = 5;
        bge[5].textureView = ramp_view;
        var bgd = std.mem.zeroes(c.WGPUBindGroupDescriptor);
        bgd.layout = bgl;
        bgd.entryCount = 6;
        bgd.entries = &bge;
        g.bind_group = c.wgpuDeviceCreateBindGroup(g.device, &bgd);

        var pld = std.mem.zeroes(c.WGPUPipelineLayoutDescriptor);
        pld.bindGroupLayoutCount = 1;
        pld.bindGroupLayouts = &bgl;
        const pl = c.wgpuDeviceCreatePipelineLayout(g.device, &pld);

        const code = @embedFile("ui.wgsl");
        var wgsl = std.mem.zeroes(c.WGPUShaderSourceWGSL);
        wgsl.chain.sType = c.WGPUSType_ShaderSourceWGSL;
        wgsl.code = sv(code);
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
        return g;
    }

    pub fn configure(self: *Gpu, w: u32, h: u32) void {
        var cfg = std.mem.zeroes(c.WGPUSurfaceConfiguration);
        cfg.device = self.device;
        cfg.format = self.format;
        cfg.usage = self.usage;
        cfg.width = w;
        cfg.height = h;
        cfg.alphaMode = self.alpha_mode;
        cfg.presentMode = self.present_mode;
        c.wgpuSurfaceConfigure(self.surface, &cfg);
        self.width = w;
        self.height = h;
        if (self.width != 0) {} // ubo written per frame
    }

    pub const FrameTimes = struct { acquire_ns: u64 = 0, encode_ns: u64 = 0, submit_ns: u64 = 0, present_ns: u64 = 0, ok: bool = false, status: u32 = 0 };

    /// Acquire, encode one instanced draw, submit, present. Optionally reads the frame back (RGBA).
    pub fn frame(self: *Gpu, instances: []const Instance, clear: [4]f64, readback: ?*[]u8, alloc: std.mem.Allocator) FrameTimes {
        var t = FrameTimes{};
        const t0 = cz.nowNs();
        var st = std.mem.zeroes(c.WGPUSurfaceTexture);
        c.wgpuSurfaceGetCurrentTexture(self.surface, &st);
        const t1 = cz.nowNs();
        t.acquire_ns = t1 - t0;
        t.status = @intCast(st.status);
        if (st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
            if (st.texture != null) c.wgpuTextureRelease(st.texture);
            self.configure(self.width, self.height);
            return t;
        }
        const view = c.wgpuTextureCreateView(st.texture, null);
        const uni = [4]f32{ @floatFromInt(self.width), @floatFromInt(self.height), self.ramp_rows[0], self.ramp_rows[1] };
        c.wgpuQueueWriteBuffer(self.queue, self.ubo, 0, &uni, 16);
        const n = @min(instances.len, self.ibuf_cap);
        if (n > 0) c.wgpuQueueWriteBuffer(self.queue, self.ibuf, 0, instances.ptr, n * @sizeOf(Instance));

        const enc = c.wgpuDeviceCreateCommandEncoder(self.device, null);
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
        c.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
        if (n > 0) {
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.ibuf, 0, n * @sizeOf(Instance));
            c.wgpuRenderPassEncoderDraw(pass, 4, @intCast(n), 0, 0);
        }
        c.wgpuRenderPassEncoderEnd(pass);

        var rb_buf: c.WGPUBuffer = null;
        const bpr: u32 = (self.width * 4 + 255) & ~@as(u32, 255);
        if (readback != null and self.can_copy_src) {
            var bd = std.mem.zeroes(c.WGPUBufferDescriptor);
            bd.size = @as(u64, bpr) * self.height;
            bd.usage = c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_MapRead;
            rb_buf = c.wgpuDeviceCreateBuffer(self.device, &bd);
            var srcinfo = std.mem.zeroes(c.WGPUTexelCopyTextureInfo);
            srcinfo.texture = st.texture;
            srcinfo.aspect = c.WGPUTextureAspect_All;
            var dstinfo = std.mem.zeroes(c.WGPUTexelCopyBufferInfo);
            dstinfo.buffer = rb_buf;
            dstinfo.layout.bytesPerRow = bpr;
            dstinfo.layout.rowsPerImage = self.height;
            const ext = c.WGPUExtent3D{ .width = self.width, .height = self.height, .depthOrArrayLayers = 1 };
            c.wgpuCommandEncoderCopyTextureToBuffer(enc, &srcinfo, &dstinfo, &ext);
        }
        const cmd = c.wgpuCommandEncoderFinish(enc, null);
        const t2 = cz.nowNs();
        t.encode_ns = t2 - t1;
        c.wgpuQueueSubmit(self.queue, 1, &cmd);
        const t3 = cz.nowNs();
        t.submit_ns = t3 - t2;
        _ = c.wgpuSurfacePresent(self.surface);
        t.present_ns = cz.nowNs() - t3;
        t.ok = true;

        if (rb_buf) |buf| {
            const MapCtx = struct {
                done: bool = false,
                fn cb(status: c.WGPUMapAsyncStatus, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const s: *@This() = @ptrCast(@alignCast(ud1));
                    if (status != c.WGPUMapAsyncStatus_Success) std.debug.print("map failed: {s}\n", .{svSlice(message)});
                    s.done = true;
                }
            };
            var mctx = MapCtx{};
            var mcb = std.mem.zeroes(c.WGPUBufferMapCallbackInfo);
            mcb.mode = c.WGPUCallbackMode_AllowProcessEvents;
            mcb.callback = MapCtx.cb;
            mcb.userdata1 = &mctx;
            const size: usize = @as(usize, bpr) * self.height;
            _ = c.wgpuBufferMapAsync(buf, c.WGPUMapMode_Read, 0, size, mcb);
            while (!mctx.done) {
                self.pumpWait();
                c.wgpuInstanceProcessEvents(self.instance);
            }
            const src: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buf, 0, size));
            const out = alloc.alloc(u8, self.width * self.height * 4) catch unreachable;
            const bgra = self.format == c.WGPUTextureFormat_BGRA8Unorm or self.format == c.WGPUTextureFormat_BGRA8UnormSrgb;
            for (0..self.height) |y| {
                for (0..self.width) |x| {
                    const s = src[y * bpr + x * 4 ..][0..4];
                    const d = out[(y * self.width + x) * 4 ..][0..4];
                    if (bgra) {
                        d.* = .{ s[2], s[1], s[0], s[3] };
                    } else d.* = s.*;
                }
            }
            c.wgpuBufferUnmap(buf);
            c.wgpuBufferRelease(buf);
            readback.?.* = out;
        }

        c.wgpuCommandBufferRelease(cmd);
        c.wgpuRenderPassEncoderRelease(pass);
        c.wgpuCommandEncoderRelease(enc);
        c.wgpuTextureViewRelease(view);
        c.wgpuTextureRelease(st.texture);
        return t;
    }

    fn waitIdle(self: *Gpu) void {
        const Ctx = struct {
            done: bool = false,
            fn cb(_: c.WGPUQueueWorkDoneStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const s: *@This() = @ptrCast(@alignCast(ud1));
                s.done = true;
            }
        };
        var ctx = Ctx{};
        var info = std.mem.zeroes(c.WGPUQueueWorkDoneCallbackInfo);
        info.mode = c.WGPUCallbackMode_AllowProcessEvents;
        info.callback = Ctx.cb;
        info.userdata1 = &ctx;
        _ = c.wgpuQueueOnSubmittedWorkDone(self.queue, info);
        while (!ctx.done) {
            self.pumpWait();
            c.wgpuInstanceProcessEvents(self.instance);
        }
    }

    /// GPU throughput without the compositor: render the same frame `n` times into an offscreen
    /// target of surface size, back to back, and time until the queue drains. Returns ms/frame.
    pub fn offscreenBench(self: *Gpu, instances: []const Instance, n: u32) struct { gpu_ms: f64, cpu_encode_ms: f64 } {
        var td = std.mem.zeroes(c.WGPUTextureDescriptor);
        td.usage = c.WGPUTextureUsage_RenderAttachment;
        td.dimension = c.WGPUTextureDimension_2D;
        td.size = .{ .width = self.width, .height = self.height, .depthOrArrayLayers = 1 };
        td.format = self.format;
        td.mipLevelCount = 1;
        td.sampleCount = 1;
        const tex = c.wgpuDeviceCreateTexture(self.device, &td);
        const view = c.wgpuTextureCreateView(tex, null);
        const uni = [4]f32{ @floatFromInt(self.width), @floatFromInt(self.height), self.ramp_rows[0], self.ramp_rows[1] };
        c.wgpuQueueWriteBuffer(self.queue, self.ubo, 0, &uni, 16);
        const cnt = @min(instances.len, self.ibuf_cap);
        c.wgpuQueueWriteBuffer(self.queue, self.ibuf, 0, instances.ptr, cnt * @sizeOf(Instance));
        var enc_ns: u64 = 0;
        var t0: u64 = 0;
        var i: u32 = 0;
        while (i < n + 10) : (i += 1) {
            if (i == 10) {
                self.waitIdle();
                t0 = cz.nowNs();
                enc_ns = 0;
            }
            const te = cz.nowNs();
            const enc = c.wgpuDeviceCreateCommandEncoder(self.device, null);
            var ca = std.mem.zeroes(c.WGPURenderPassColorAttachment);
            ca.view = view;
            ca.depthSlice = std.math.maxInt(u32);
            ca.loadOp = c.WGPULoadOp_Clear;
            ca.storeOp = c.WGPUStoreOp_Store;
            var rp = std.mem.zeroes(c.WGPURenderPassDescriptor);
            rp.colorAttachmentCount = 1;
            rp.colorAttachments = &ca;
            const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &rp);
            c.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
            c.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.ibuf, 0, cnt * @sizeOf(Instance));
            c.wgpuRenderPassEncoderDraw(pass, 4, @intCast(cnt), 0, 0);
            c.wgpuRenderPassEncoderEnd(pass);
            const cmd = c.wgpuCommandEncoderFinish(enc, null);
            c.wgpuQueueSubmit(self.queue, 1, &cmd);
            c.wgpuCommandBufferRelease(cmd);
            c.wgpuRenderPassEncoderRelease(pass);
            c.wgpuCommandEncoderRelease(enc);
            enc_ns += cz.nowNs() - te;
            self.pump();
        }
        self.waitIdle();
        const total = cz.nowNs() - t0;
        c.wgpuTextureViewRelease(view);
        c.wgpuTextureRelease(tex);
        const nf: f64 = @floatFromInt(n);
        return .{ .gpu_ms = @as(f64, @floatFromInt(total)) / 1e6 / nf, .cpu_encode_ms = @as(f64, @floatFromInt(enc_ns)) / 1e6 / nf };
    }

    pub fn presentModeName(m: c.WGPUPresentMode) []const u8 {
        return switch (m) {
            c.WGPUPresentMode_Fifo => "fifo",
            c.WGPUPresentMode_FifoRelaxed => "fifo-relaxed",
            c.WGPUPresentMode_Immediate => "immediate",
            c.WGPUPresentMode_Mailbox => "mailbox",
            else => "?",
        };
    }
};
