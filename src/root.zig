//! Host-testable root of the nihOS implementation.
//!
//! Hardware-specific code will live below `arch`, `soc`, and `board`. The
//! kernel imports only the stable platform ABI, never ESP-IDF headers.

pub const ccid = @import("ccid");
pub const jpki = @import("usb/jpki.zig");
pub const card_input_support = @import("card/input_support.zig");
pub const card_service = @import("card/service.zig");
pub const card_pin_entry = @import("card/pin_entry.zig");
pub const card_result_input = @import("card/result_input.zig");
pub const card_ccid_owner = @import("card/ccid_owner.zig");
pub const tab5_touch = @import("board/tab5/touch.zig");
pub const tab5_touch_feedback = @import("board/tab5/touch_feedback.zig");
pub const card_pin_graphics = @import("graphics/card_pin.zig");
pub const keypad_demo = @import("card/keypad_demo.zig");
pub const keypad_plan = @import("graphics/keypad_plan.zig");
pub const graphics_surface = @import("surface");
pub const graphics_canvas = @import("canvas");
pub const card_splash = @import("graphics/card_splash.zig");
pub const usb_host = @import("soc/esp32p4/usb_host.zig");
pub const usb_descriptors = @import("usb/descriptors.zig");
pub const boot_i2c = @import("board/tab5/boot_i2c.zig");
pub const version = "0.0.0";
pub const block_reader = @import("storage/block.zig");
pub const storage_rpc = @import("kernel/storage_rpc.zig");
pub const experimental_storage = @import("storage/experimental.zig");
pub const record_log = @import("diagnostics/record.zig");
pub const high_sram_layout = @import("platform/native/high_sram_layout.zig");
pub const native_stack_layout = @import("platform/native/stack_layout.zig");
pub const riscv32_context = @import("arch/riscv32/context.zig");
pub const riscv32_pmp = @import("arch/riscv32/pmp.zig");
pub const riscv32_trap = @import("arch/riscv32/trap.zig");
pub const esp32p4_timer_group = @import("soc/esp32p4/timer_group.zig");
pub const esp32p4_software_ipi = @import("soc/esp32p4/software_ipi.zig");
pub const esp32p4_psram = @import("soc/esp32p4/psram.zig");
pub const esp32p4_sdmmc = @import("soc/esp32p4/sdmmc.zig");
pub const sdmmc_host = @import("io/sdmmc_host.zig");
pub const esp32p4_psram_supply = @import("soc/esp32p4/psram_supply.zig");
pub const esp32p4_psram_mapping = @import("soc/esp32p4/psram_mapping.zig");
pub const esp32p4_lp_core = @import("soc/esp32p4/lp_core.zig");
pub const esp32p4_suspend = @import("soc/esp32p4/suspend.zig");
pub const page_pool = @import("kernel/page_pool.zig");
pub const memory_broker = @import("kernel/memory_broker.zig");
pub const development_memory = @import("kernel/development_memory.zig");
pub const arena = @import("kernel/arena.zig");
pub const core_arena = @import("kernel/core_arena.zig");
pub const buddy_heap = @import("kernel/buddy_heap.zig");
pub const task_resources = @import("kernel/task_resources.zig");
pub const scheduler = @import("kernel/scheduler.zig");
pub const spsc_mailbox = @import("kernel/spsc_mailbox.zig");
pub const spsc_ring = @import("kernel/spsc_ring.zig");
pub const spsc_channel = @import("kernel/spsc_channel.zig");
pub const remote_events = @import("kernel/remote_events.zig");
pub const park = @import("kernel/park.zig");
pub const tick_counter = @import("kernel/tick_counter.zig");
pub const tick_clock = @import("kernel/tick_clock.zig");
pub const task_control = @import("kernel/task_control.zig");
pub const fp_vectors = @import("kernel/fp_vectors.zig");
pub const test_pattern = @import("graphics/test_pattern.zig");
pub const console = @import("console.zig");
pub const font_stack_lifetime = @import("graphics/font_stack_lifetime.zig");
pub const text_context = @import("graphics/text_context.zig");
pub const ruby_layout = @import("graphics/ruby_layout.zig");
pub const japanese_break = @import("graphics/japanese_break.zig");
pub const line_layout = @import("graphics/line_layout.zig");
pub const surface = @import("surface");
pub const raster_lease = @import("graphics/raster_lease.zig");
pub const font_protocol = @import("graphics/font_protocol.zig");
pub const boot_graphics = @import("graphics/boot_graphics.zig");
pub const tab5_boot_i2c = @import("board/tab5/boot_i2c.zig");
pub const tab5_display = @import("board/tab5/display.zig");
pub const psram_tuning = @import("soc/esp32p4/psram_tuning.zig");
pub const psram_mpll = @import("soc/esp32p4/psram_mpll.zig");
pub const cpu_clock = @import("soc/esp32p4/cpu_clock.zig");
pub const tab5_panels = @import("board/tab5/panels.zig");
pub const display_dcs = @import("board/tab5/dcs.zig");
pub const scanout_state = @import("board/tab5/scanout_state.zig");
pub const platform_abi = @import("platform/abi.zig");
pub const esp_at = @import("net/esp_at.zig");
pub const at_controller = @import("net/at_controller.zig");
pub const c6_sdio = @import("net/c6_sdio.zig");
pub const esp32p4_sdio = @import("soc/esp32p4/sdio.zig");
pub const animation = @import("app/animation.zig");
pub const app_protocol = @import("app/protocol.zig");
pub const plot_app = @import("app/plot_app.zig");
pub const animated_plot = @import("graphics/animated_plot.zig");

test {
    _ = experimental_storage;
    _ = @import("platform/native/foreground_timer.zig");
    _ = cpu_clock;
    _ = ccid;
    _ = jpki;
    _ = card_input_support;
    _ = card_service;
    _ = card_pin_entry;
    _ = card_result_input;
    _ = card_ccid_owner;
    _ = tab5_touch;
    _ = tab5_touch_feedback;
    _ = card_pin_graphics;
    _ = keypad_demo;
    _ = keypad_plan;
    _ = graphics_surface;
    _ = graphics_canvas;
    _ = @import("graphics/card_canvas_test.zig");
    _ = card_splash;
    _ = @import("graphics/keypad_atlas_test.zig");
    _ = @import("graphics/card_read_result.zig");
    _ = @import("card/wire_policy.zig");
    _ = @import("card/surface.zig");
    _ = @import("card/license.zig");
    _ = @import("card/presence.zig");
    _ = @import("card/extended_test.zig");
    _ = @import("card/jis0208.zig");
    _ = @import("card/service_test.zig");
    _ = usb_host;
    _ = usb_descriptors;
    _ = boot_i2c;
    _ = block_reader;
    _ = @import("fs/io_leases_test.zig");
    _ = @import("fs/io_stop.zig");
    _ = @import("fs/sdmmc_owner_test.zig");
    _ = @import("fs/vfs_test.zig");
    _ = @import("fs/vfs_rpc_test.zig");
    _ = @import("fs/vfs_multi_writer_test.zig");
    _ = @import("fs/vfs_wakeup_test.zig");
    _ = storage_rpc;
    _ = @import("kernel/storage_rpc_test.zig");
    _ = record_log;
    _ = native_stack_layout;
    _ = high_sram_layout;
    _ = riscv32_context;
    _ = riscv32_pmp;
    _ = riscv32_trap;
    _ = esp32p4_timer_group;
    _ = esp32p4_software_ipi;
    _ = esp32p4_psram;
    _ = esp32p4_sdmmc;
    _ = sdmmc_host;
    _ = @import("io/sdmmc_shared_test.zig");
    _ = @import("soc/esp32p4/reset_capture.zig");
    _ = esp32p4_lp_core;
    _ = esp32p4_suspend;
    _ = esp32p4_psram_supply;
    _ = esp32p4_psram_mapping;
    _ = @import("soc/esp32p4/psram_mapping_test.zig");
    _ = @import("soc/esp32p4/psram_test.zig");
    _ = page_pool;
    _ = memory_broker;
    _ = development_memory;
    _ = @import("kernel/memory_broker_test.zig");
    _ = arena;
    _ = core_arena;
    _ = buddy_heap;
    _ = task_resources;
    _ = @import("kernel/task_resources_test.zig");
    _ = @import("kernel/task_pools_test.zig");
    _ = task_resources.slab;
    _ = @import("kernel/slab_test.zig");
    _ = @import("kernel/size_pool_test.zig");
    _ = @import("kernel/c_allocator_test.zig");
    _ = @import("kernel/buddy_heap_test.zig");
    _ = scheduler;
    _ = spsc_ring;
    _ = spsc_mailbox;
    _ = @import("kernel/spsc_mailbox_test.zig");
    _ = spsc_channel;
    _ = @import("kernel/spsc_channel_test.zig");
    _ = remote_events;
    _ = @import("kernel/remote_events_test.zig");
    _ = park;
    _ = tick_counter;
    _ = tick_clock;
    _ = task_control;
    _ = fp_vectors;
    _ = @import("kernel/task_control_test.zig");
    _ = test_pattern;
    _ = boot_graphics;
    _ = animation;
    _ = app_protocol;
    _ = plot_app;
    _ = animated_plot;
    _ = font_protocol;
    _ = raster_lease;
    _ = surface;
    _ = line_layout;
    _ = japanese_break;
    _ = ruby_layout;
    _ = text_context;
    _ = font_stack_lifetime;
    _ = console;
    _ = tab5_boot_i2c;
    _ = @import("board/tab5/rtc.zig");
    _ = @import("board/tab5/bmi270.zig");
    _ = @import("board/tab5/es8388.zig");
    _ = @import("audio/tone.zig");
    _ = @import("audio/capture_probe.zig");
    _ = @import("device/control.zig");
    _ = @import("storage/control.zig");
    _ = @import("input/pointer.zig");
    _ = @import("serial/half_duplex.zig");
    _ = @import("board/tab5/es7210.zig");
    _ = @import("audio/playback_probe.zig");
    _ = @import("net/ble_hci.zig");
    _ = tab5_display;
    _ = tab5_panels;
    _ = display_dcs;
    _ = scanout_state;
    _ = @import("platform/native/external_layout.zig");
    _ = psram_mpll;
    _ = psram_tuning;
    _ = platform_abi;
    _ = esp_at;
    _ = @import("net/esp_at_test.zig");
    _ = at_controller;
    _ = @import("net/at_controller_test.zig");
    _ = @import("net/wifi_station_test.zig");
    _ = @import("net/hosted_test.zig");
    _ = @import("net/sntp_test.zig");
    _ = @import("net/ipv6_test.zig");
    _ = c6_sdio;
    _ = @import("net/c6_sdio_test.zig");
    _ = @import("net/hosted_tx_plan_test.zig");
    _ = @import("net/hosted_tx_staging_test.zig");
    _ = @import("net/hosted_long_sender_test.zig");
    _ = @import("net/hosted_long_dma_test.zig");
    _ = @import("net/hosted_long_storage_test.zig");
    _ = @import("net/hosted_long_integration_test.zig");
    _ = @import("net/hosted_dma_bus_test.zig");
    _ = @import("net/long_udp_probe_test.zig");
    _ = @import("platform/native/hosted_long_cache_test.zig");
    _ = @import("net/c6_link_test.zig");
    _ = esp32p4_sdio;
    _ = @import("soc/esp32p4/sdio_test.zig");
}

test "Tab5 scanout reservation uses identity-mapped PSRAM pages" {
    const std = @import("std");
    for ([_]u32{ 4, 8, 16, 32, 64 }) |mib| {
        const capacity = mib * 1024 * 1024;
        const selected = tab5_display.layout(capacity).?;
        const first = (selected.frame_start - esp32p4_psram_mapping.virtual_base) / esp32p4_psram_mapping.page_bytes;
        for (0..tab5_display.reserve_bytes / esp32p4_psram_mapping.page_bytes) |offset| {
            const page = first + @as(u32, @intCast(offset));
            try std.testing.expectEqual(page, esp32p4_psram_mapping.physicalPage(capacity, page).?);
        }
    }
}

test {
    _ = @import("platform/native/sqld_page_cache.zig");
    _ = @import("platform/native/sqld_layout.zig");
    _ = @import("graphics/paged_font.zig");
    _ = @import("card/license_crypto.zig");
    _ = @import("card/license_trust.zig");
    _ = @import("card/license_session_test.zig");
    _ = @import("security/device_key.zig");
    _ = @import("security/tls_trust.zig");
    _ = @import("net/https_client.zig");
    _ = @import("net/dns_client.zig");
    _ = @import("sync/client.zig");
    _ = @import("xy/scratch.zig");
    _ = @import("xy/paged_conversion.zig");
    _ = @import("xy/async_conversion.zig");
    _ = @import("xy/async_ime_session.zig");
    _ = @import("xy/ime_page_queue.zig");
}

test "device key durable lifecycle over xy storage.Client" {
    const std = @import("std");
    const dk = @import("security/device_key.zig");
    const storage = @import("xy/storage.zig");
    const FakeStore = struct {
        exists: bool = false,
        len: usize = 0,
        data: [512]u8 = @splat(0),
        fail_next: ?storage.Error = null,

        fn call(ctx: ?*anyopaque, req: storage.Request, out: []u8) storage.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail_next) |err| {
                self.fail_next = null;
                return err;
            }
            switch (req.operation) {
                .begin, .sync, .rollback, .close => return "0",
                .open => {
                    if (req.offset == 1) {
                        self.exists = true;
                        self.len = 0;
                        return "1";
                    }
                    if (!self.exists) return error.StorageNotFound;
                    return "1";
                },
                .resize => {
                    self.len = req.offset;
                    return "0";
                },
                .write => {
                    const end = @as(usize, req.offset) + req.text.len;
                    if (end > self.data.len) return error.StorageFull;
                    @memcpy(self.data[req.offset..end], req.text);
                    if (end > self.len) self.len = end;
                    return "0";
                },
                .stat => return std.fmt.bufPrint(out, "{d}", .{self.len}) catch return error.StorageFailed,
                .read => {
                    const start: usize = req.offset;
                    const count: usize = req.count;
                    if (start + count > self.len) return error.StorageFailed;
                    var pos: usize = 0;
                    out[pos] = '(';
                    pos += 1;
                    for (0..count) |i| {
                        if (i > 0) {
                            out[pos] = ' ';
                            pos += 1;
                        }
                        const num = std.fmt.bufPrint(out[pos..], "{d}", .{self.data[start + i]}) catch return error.StorageFailed;
                        pos += num.len;
                    }
                    out[pos] = ')';
                    pos += 1;
                    return out[0..pos];
                },
                .remove => {
                    self.exists = false;
                    self.len = 0;
                    @memset(&self.data, 0);
                    return "0";
                },
                else => return error.StorageFailed,
            }
        }
    };
    var store = FakeStore{};
    const client = storage.Client{ .provider = .{ .context = &store, .call = FakeStore.call } };
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i * 3 + 17);
    var kp = try dk.KeyPair.generate(&seed, 1);
    const saved_id = kp.key_id;
    const saved_pub = kp.public_sec1;
    try dk.saveToStorage(client, dk.default_store_name, &kp);
    kp.wipe();
    var reloaded = try dk.loadFromStorage(client, dk.default_store_name);
    defer reloaded.wipe();
    try std.testing.expectEqualSlices(u8, &saved_id, &reloaded.key_id);
    const sig = try reloaded.sign("after reboot", null);
    try dk.verify(&saved_pub, "after reboot", &sig);
    store.fail_next = error.StorageUnavailable;
    try std.testing.expectError(error.StorageUnavailable, dk.loadFromStorage(client, dk.default_store_name));
    try dk.revokeFromStorage(client, dk.default_store_name);
    try std.testing.expectError(error.StorageNotFound, dk.loadFromStorage(client, dk.default_store_name));
}

test "device_key signs NIHOS-AUTH-V1 HTTPS request formatted by https_client" {
    const std = @import("std");
    const dk = @import("security/device_key.zig");
    const https = @import("net/https_client.zig");
    var seed: [32]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @truncate(i * 11 + 5);
    var kp = try dk.KeyPair.generate(&seed, 3);
    defer kp.wipe();
    const body = "{\"books\":1}";
    var body_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(body, &body_hash, .{});
    const ts: u64 = 1798600000;
    const sig = try kp.signAuthRequest("POST", "/v1/sync", ts, &body_hash, null);
    try dk.verifyAuthRequest(&kp.public_sec1, "POST", "/v1/sync", ts, &body_hash, &sig);

    var req_buf: [1024]u8 = undefined;
    const req = try https.formatRequest(&req_buf, .{
        .method = "POST",
        .host = "sync.nihos.example",
        .path = "/v1/sync",
        .content_type = "application/json",
        .body = body,
        .auth = .{
            .key_id_hex = kp.keyIdHex(),
            .timestamp_unix = ts,
            .nonce_hex = @splat('c'),
            .sig_raw = sig,
        },
    });
    try std.testing.expect(std.mem.indexOf(u8, req, "X-Nihos-Key-Id: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "X-Nihos-Signature: ") != null);
}

test "trust store NIHOS-TRUST-1 round-trips over xy storage.Client" {
    const std = @import("std");
    const trust = @import("security/tls_trust.zig");
    const storage = @import("xy/storage.zig");
    const FakeStore = struct {
        exists: bool = false,
        len: usize = 0,
        data: [2048]u8 = @splat(0),
        fn call(ctx: ?*anyopaque, req: storage.Request, out: []u8) storage.Error![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (req.operation) {
                .begin, .sync, .rollback, .close => return "0",
                .open => {
                    if (req.offset == 1) {
                        self.exists = true;
                        self.len = 0;
                        return "1";
                    }
                    return if (self.exists) "1" else error.StorageNotFound;
                },
                .resize => {
                    self.len = req.offset;
                    return "0";
                },
                .write => {
                    const end = @as(usize, req.offset) + req.text.len;
                    if (end > self.data.len) return error.StorageFull;
                    @memcpy(self.data[req.offset..end], req.text);
                    if (end > self.len) self.len = end;
                    return "0";
                },
                .stat => return std.fmt.bufPrint(out, "{d}", .{self.len}) catch return error.StorageFailed,
                .read => {
                    const start: usize = req.offset;
                    const count: usize = req.count;
                    if (start + count > self.len) return error.StorageFailed;
                    var pos: usize = 0;
                    out[pos] = '(';
                    pos += 1;
                    for (0..count) |i| {
                        if (i > 0) {
                            out[pos] = ' ';
                            pos += 1;
                        }
                        const num = std.fmt.bufPrint(out[pos..], "{d}", .{self.data[start + i]}) catch return error.StorageFailed;
                        pos += num.len;
                    }
                    out[pos] = ')';
                    pos += 1;
                    return out[0..pos];
                },
                else => return error.StorageFailed,
            }
        }
    };
    var fake = FakeStore{};
    const client = storage.Client{ .provider = .{ .context = &fake, .call = FakeStore.call } };
    const store = try std.testing.allocator.create(trust.TrustStore);
    defer std.testing.allocator.destroy(store);
    store.initInPlace();
    try store.revokeFingerprint(@splat(0x7e));
    var scratch: [2048]u8 = undefined;
    try store.saveToStorage(client, trust.default_store_name, &scratch);

    const reloaded = try std.testing.allocator.create(trust.TrustStore);
    defer std.testing.allocator.destroy(reloaded);
    try reloaded.loadFromStorage(client, trust.default_store_name, &scratch);
    try std.testing.expect(reloaded.isRevoked(&@splat(0x7e)));
    try std.testing.expectEqual(store.generation, reloaded.generation);
}
