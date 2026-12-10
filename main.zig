const std = @import("std");
const linux = std.os.linux;

const PORT: u16 = 8080;
const DATA_FILE = "pins.json";

fn errCheck(rc: usize) !usize {
    const signed: isize = @bitCast(rc);
    if (signed < 0) return error.SyscallFailed;
    return rc;
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    ensureDataFile(alloc);

    const sock_rc = try errCheck(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0));
    const sock: i32 = @intCast(sock_rc);
    defer closeFd(sock);

    const opt_val: i32 = 1;
    _ = linux.setsockopt(sock, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&opt_val), @sizeOf(i32));

    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, PORT),
        .addr = 0,
        .zero = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };

    _ = try errCheck(linux.bind(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    _ = try errCheck(linux.listen(sock, 64));

    std.debug.print("map-app running at http://127.0.0.1:{d}\n", .{PORT});

    while (true) {
        const cli_rc = linux.accept(sock, null, null);
        const cli_signed: isize = @bitCast(cli_rc);
        if (cli_signed < 0) continue;
        const client: i32 = @intCast(cli_rc);
        handleClient(alloc, client);
        closeFd(client);
    }
}

const ByteBuf = struct {
    items: []u8 = &.{},

    fn append(self: *ByteBuf, alloc: std.mem.Allocator, c: u8) !void {
        try self.appendSlice(alloc, &.{c});
    }

    fn appendSlice(self: *ByteBuf, alloc: std.mem.Allocator, slice: []const u8) !void {
        if (slice.len == 0) return;
        const old_len = self.items.len;
        const new_len = old_len + slice.len;
        if (self.items.len == 0) {
            const buf = try alloc.alloc(u8, new_len);
            @memcpy(buf, slice);
            self.items = buf;
        } else {
            self.items = try alloc.realloc(self.items, new_len);
            @memcpy(self.items[old_len..new_len], slice);
        }
    }

    fn deinit(self: *ByteBuf, alloc: std.mem.Allocator) void {
        if (self.items.len > 0) {
            alloc.free(self.items);
            self.items = &.{};
        }
    }

    fn toOwnedSlice(self: *ByteBuf, alloc: std.mem.Allocator) ![]u8 {
        _ = alloc;
        const out = self.items;
        self.items = &.{};
        return out;
    }
};

fn ensureDataFile(alloc: std.mem.Allocator) void {
    const existing = readFileAlloc(alloc, DATA_FILE);
    if (existing == null) {
        writeFileAll(DATA_FILE, "[]");
    } else {
        alloc.free(existing.?);
    }
}

fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    var zpath_buf: [256]u8 = undefined;
    if (path.len >= zpath_buf.len) return null;
    @memcpy(zpath_buf[0..path.len], path);
    zpath_buf[path.len] = 0;

    const rc = linux.openat(linux.AT.FDCWD, @ptrCast(&zpath_buf), .{ .ACCMODE = .RDONLY }, 0);
    const signed: isize = @bitCast(rc);
    if (signed < 0) return null;
    const fd: i32 = @intCast(rc);
    defer closeFd(fd);

    var out = ByteBuf{};
    var buf: [4096]u8 = undefined;
    while (true) {
        const r_rc = linux.read(fd, &buf, buf.len);
        const r_signed: isize = @bitCast(r_rc);
        if (r_signed < 0) return null;
        if (r_rc == 0) break;
        out.appendSlice(alloc, buf[0..r_rc]) catch return null;
    }
    return out.toOwnedSlice(alloc) catch null;
}

fn writeFileAll(path: []const u8, data: []const u8) void {
    var zpath_buf: [256]u8 = undefined;
    if (path.len >= zpath_buf.len) return;
    @memcpy(zpath_buf[0..path.len], path);
    zpath_buf[path.len] = 0;

    const rc = linux.openat(linux.AT.FDCWD, @ptrCast(&zpath_buf), .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
    }, 0o644);
    const signed: isize = @bitCast(rc);
    if (signed < 0) return;
    const fd: i32 = @intCast(rc);
    defer closeFd(fd);

    var sent: usize = 0;
    while (sent < data.len) {
        const w_rc = linux.write(fd, data[sent..].ptr, data[sent..].len);
        const w_signed: isize = @bitCast(w_rc);
        if (w_signed <= 0) return;
        sent += w_rc;
    }
}

fn writeAllSock(sock: i32, data: []const u8) void {
    var sent: usize = 0;
    while (sent < data.len) {
        const w_rc = linux.write(sock, data[sent..].ptr, data[sent..].len);
        const w_signed: isize = @bitCast(w_rc);
        if (w_signed <= 0) return;
        sent += w_rc;
    }
}

fn sendResponse(sock: i32, status: []const u8, content_type: []const u8, body: []const u8) void {
    var hdr_buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, content_type, body.len },
    ) catch return;
    writeAllSock(sock, hdr);
    writeAllSock(sock, body);
}

fn handleClient(alloc: std.mem.Allocator, client: i32) void {
    var req_buf: [65536]u8 = undefined;
    var total: usize = 0;
    while (total < req_buf.len) {
        const r_rc = linux.read(client, req_buf[total..].ptr, req_buf.len - total);
        const r_signed: isize = @bitCast(r_rc);
        if (r_signed <= 0) break;
        total += r_rc;
        if (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n")) |hdr_end| {
            const headers_part = req_buf[0..hdr_end];
            const body_start = hdr_end + 4;
            const content_len = parseContentLength(headers_part);
            if (total >= body_start + content_len) break;
        }
    }
    if (total == 0) return;

    const raw = req_buf[0..total];
    const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse return;
    const req_line = raw[0..line_end];

    var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
    const method = parts.next() orelse return;
    const target = parts.next() orelse return;

    const hdr_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse total;
    const body = if (hdr_end + 4 <= total) raw[hdr_end + 4 .. total] else "";

    if (std.mem.eql(u8, method, "GET") and (std.mem.eql(u8, target, "/") or std.mem.eql(u8, target, "/index.html"))) {
        sendResponse(client, "200 OK", "text/html; charset=utf-8", INDEX_HTML);
        return;
    }

    if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, target, "/api/pins")) {
        const json_data = readFileAlloc(alloc, DATA_FILE) orelse return sendResponse(client, "200 OK", "application/json", "[]");
        defer alloc.free(json_data);
        sendResponse(client, "200 OK", "application/json", json_data);
        return;
    }

    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, target, "/api/pins")) {
        const existing_str = readFileAlloc(alloc, DATA_FILE) orelse blk: {
            const s = alloc.dupe(u8, "[]") catch return;
            break :blk s;
        };
        defer alloc.free(existing_str);

        const trimmed_existing = std.mem.trim(u8, existing_str, " \r\n\t");
        const trimmed_body = std.mem.trim(u8, body, " \r\n\t");
        if (trimmed_body.len == 0 or trimmed_body[0] != '{') {
            sendResponse(client, "400 Bad Request", "application/json", "{\"error\":\"Expected JSON object\"}");
            return;
        }

        var out = ByteBuf{};
        defer out.deinit(alloc);
        out.append(alloc, '[') catch return;
        out.appendSlice(alloc, trimmed_body) catch return;

        if (trimmed_existing.len > 2 and trimmed_existing[0] == '[') {
            const inner = std.mem.trim(u8, trimmed_existing[1 .. trimmed_existing.len - 1], " \r\n\t");
            if (inner.len > 0) {
                out.appendSlice(alloc, ",\n") catch return;
                out.appendSlice(alloc, inner) catch return;
            }
        }
        out.append(alloc, ']') catch return;

        const out_slice = out.toOwnedSlice(alloc) catch return;
        defer alloc.free(out_slice);
        writeFileAll(DATA_FILE, out_slice);

        sendResponse(client, "201 Created", "application/json", "{\"ok\":true}");
        return;
    }

    if (std.mem.eql(u8, method, "DELETE") and std.mem.startsWith(u8, target, "/api/pins?id=")) {
        const target_id = target["/api/pins?id=".len..];
        const existing_str = readFileAlloc(alloc, DATA_FILE) orelse return sendResponse(client, "200 OK", "application/json", "{\"ok\":true}");
        defer alloc.free(existing_str);

        const filtered = removePinById(alloc, existing_str, target_id) orelse existing_str;
        defer if (filtered.ptr != existing_str.ptr) alloc.free(filtered);
        writeFileAll(DATA_FILE, filtered);

        sendResponse(client, "200 OK", "application/json", "{\"ok\":true}");
        return;
    }

    sendResponse(client, "404 Not Found", "text/plain", "Not Found");
}

fn parseContentLength(headers: []const u8) usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len >= 15 and std.ascii.eqlIgnoreCase(line[0..15], "content-length:")) {
            const val_str = std.mem.trim(u8, line[15..], " \t");
            return std.fmt.parseInt(usize, val_str, 10) catch 0;
        }
    }
    return 0;
}

fn removePinById(alloc: std.mem.Allocator, json_str: []const u8, target_id: []const u8) ?[]u8 {
    var needle_buf: [256]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"id\":\"{s}\"", .{target_id}) catch return null;

    var out = ByteBuf{};
    defer out.deinit(alloc);
    out.append(alloc, '[') catch return null;
    var wrote_any = false;

    var i: usize = 0;
    while (i < json_str.len) {
        if (json_str[i] == '{') {
            var depth: usize = 0;
            var in_str = false;
            var esc = false;
            const start = i;
            while (i < json_str.len) : (i += 1) {
                const c = json_str[i];
                if (esc) {
                    esc = false;
                    continue;
                }
                if (c == '\\' and in_str) {
                    esc = true;
                    continue;
                }
                if (c == '"') in_str = !in_str;
                if (!in_str) {
                    if (c == '{') depth += 1;
                    if (c == '}') {
                        depth -= 1;
                        if (depth == 0) {
                            const obj = json_str[start .. i + 1];
                            if (std.mem.indexOf(u8, obj, needle) == null) {
                                if (wrote_any) out.appendSlice(alloc, ",\n") catch return null;
                                out.appendSlice(alloc, obj) catch return null;
                                wrote_any = true;
                            }
                            i += 1;
                            break;
                        }
                    }
                }
            }
        } else {
            i += 1;
        }
    }

    out.append(alloc, ']') catch return null;
    return out.toOwnedSlice(alloc) catch null;
}

const INDEX_HTML =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\  <meta charset="utf-8" />
    \\  <meta name="viewport" content="width=device-width, initial-scale=1" />
    \\  <title>map-app</title>
    \\  <link href="https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.css" rel="stylesheet" />
    \\  <style>
    \\    * { box-sizing: border-box; font-family: system-ui, -apple-system, sans-serif; }
    \\    body { margin: 0; display: flex; height: 100vh; overflow: hidden; background: #111827; color: #f3f4f6; }
    \\    #sidebar {
    \\      width: 360px; max-width: 100vw; background: #1f2937; border-right: 1px solid #374151;
    \\      display: flex; flex-direction: column; z-index: 2;
    \\    }
    \\    .panel { padding: 14px; border-bottom: 1px solid #374151; }
    \\    h2 { margin: 0 0 8px; font-size: 16px; color: #f9fafb; display: flex; justify-content: space-between; }
    \\    .badge { font-size: 11px; background: #f59e0b; color: #111827; padding: 2px 6px; border-radius: 4px; font-weight: 700; }
    \\    input, textarea, button {
    \\      width: 100%; padding: 8px 10px; margin-bottom: 8px; border-radius: 6px;
    \\      border: 1px solid #4b5563; background: #111827; color: #f9fafb; font-size: 13px;
    \\    }
    \\    input:focus, textarea:focus { outline: none; border-color: #3b82f6; }
    \\    button { background: #2563eb; border: none; font-weight: 600; cursor: pointer; }
    \\    button:hover { background: #1d4ed8; }
    \\    button.secondary { background: #374151; }
    \\    button.secondary:hover { background: #4b5563; }
    \\    button.danger { background: #dc2626; padding: 4px 8px; width: auto; font-size: 11px; margin: 0; }
    \\    .row { display: flex; gap: 6px; }
    \\    .hint { font-size: 11px; color: #9ca3af; margin-bottom: 8px; }
    \\    #status { font-size: 12px; color: #fbbf24; min-height: 16px; margin-bottom: 4px; }
    \\    #list { flex: 1; overflow-y: auto; padding: 10px 14px; }
    \\    .card {
    \\      background: #111827; border: 1px solid #374151; border-radius: 8px;
    \\      padding: 10px; margin-bottom: 8px; cursor: pointer;
    \\    }
    \\    .card:hover { border-color: #3b82f6; }
    \\    .card-header { display: flex; justify-content: space-between; align-items: center; gap: 8px; }
    \\    .biz { font-weight: 700; font-size: 14px; color: #60a5fa; }
    \\    .price { font-weight: 700; font-size: 13px; color: #34d399; background: #064e3b; padding: 2px 7px; border-radius: 999px; }
    \\    .addr { font-size: 12px; color: #d1d5db; margin-top: 4px; }
    \\    .notes { font-size: 11px; color: #9ca3af; margin-top: 4px; }
    \\    #map { flex: 1; position: relative; }
    \\    .maplibregl-popup-content { background: #1f2937 !important; color: #f9fafb !important; border: 1px solid #4b5563; border-radius: 8px; }
    \\    .maplibregl-popup-tip { border-top-color: #1f2937 !important; }
    \\    @media (max-width: 720px) {
    \\      body { flex-direction: column; }
    \\      #sidebar { width: 100%; height: 48vh; border-right: none; border-bottom: 1px solid #374151; }
    \\      #map { height: 52vh; }
    \\    }
    \\  </style>
    \\</head>
    \\<body>
    \\  <div id="sidebar">
    \\    <div class="panel">
    \\      <h2>map-app <span class="badge">ZIG 0.17.1</span></h2>
    \\      <div class="hint">Enter an address OR click the map. Saved directly to <code>pins.json</code>.</div>
    \\      <input id="bizName" placeholder="Business Name (e.g., Apex Auto)" />
    \\      <input id="streetAddr" placeholder="Street Address (e.g., 400 S 4th St, Las Vegas, NV)" />
    \\      <div class="row">
    \\        <input id="price" placeholder="Price (e.g., $1,250)" />
    \\        <input id="coords" placeholder="Lng, Lat (auto)" readonly />
    \\      </div>
    \\      <textarea id="notes" rows="2" placeholder="Optional metadata / notes..."></textarea>
    \\      <div id="status"></div>
    \\      <button id="saveBtn">Geocode & Save to Disk</button>
    \\      <button class="secondary" id="exportBtn">Download GeoJSON</button>
    \\    </div>
    \\    <div class="panel" style="padding: 8px 14px;">
    \\      <input id="search" placeholder="Filter by business, address, or price..." style="margin:0;" />
    \\    </div>
    \\    <div id="list"></div>
    \\  </div>
    \\
    \\  <div id="map"></div>
    \\
    \\  <script type="module">
    \\    import maplibregl from "https://unpkg.com/maplibre-gl@4.7.1/dist/maplibre-gl.mjs";
    \\
    \\    let pins = [];
    \\    let markers = [];
    \\    let selectedLngLat = null;
    \\
    \\    const map = new maplibregl.Map({
    \\      container: "map",
    \\      style: "https://tiles.openfreemap.org/styles/liberty",
    \\      center: [-115.1398, 36.1699],
    \\      zoom: 11
    \\    });
    \\    map.addControl(new maplibregl.NavigationControl());
    \\
    \\    const statusEl = document.getElementById("status");
    \\    const coordsEl = document.getElementById("coords");
    \\    const addrEl = document.getElementById("streetAddr");
    \\    const bizEl = document.getElementById("bizName");
    \\    const priceEl = document.getElementById("price");
    \\    const notesEl = document.getElementById("notes");
    \\    const searchEl = document.getElementById("search");
    \\    const listEl = document.getElementById("list");
    \\
    \\    async function loadPins() {
    \\      const res = await fetch("/api/pins");
    \\      pins = await res.json();
    \\      renderMarkers();
    \\      renderList();
    \\    }
    \\
    \\    map.on("click", async (e) => {
    \\      selectedLngLat = [e.lngLat.lng, e.lngLat.lat];
    \\      coordsEl.value = `${selectedLngLat[0].toFixed(5)}, ${selectedLngLat[1].toFixed(5)}`;
    \\      statusEl.textContent = "Reverse geocoding clicked point...";
    \\      try {
    \\        const res = await fetch(
    \\          `https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=${e.lngLat.lat}&lon=${e.lngLat.lng}`,
    \\          { headers: { "Accept": "application/json" } }
    \\        );
    \\        const data = await res.json();
    \\        if (data.display_name) addrEl.value = data.display_name;
    \\        statusEl.textContent = "Point selected. Fill metadata & save.";
    \\      } catch {
    \\        statusEl.textContent = "Coordinates captured.";
    \\      }
    \\    });
    \\
    \\    async function geocodeAddress(query) {
    \\      const url = `https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&q=${encodeURIComponent(query)}`;
    \\      const res = await fetch(url, { headers: { "Accept": "application/json" } });
    \\      const results = await res.json();
    \\      if (!results.length) return null;
    \\      return {
    \\        lng: parseFloat(results[0].lon),
    \\        lat: parseFloat(results[0].lat),
    \\        matchedAddress: results[0].display_name
    \\      };
    \\    }
    \\
    \\    document.getElementById("saveBtn").addEventListener("click", async () => {
    \\      const business = bizEl.value.trim();
    \\      const address = addrEl.value.trim();
    \\      const price = priceEl.value.trim();
    \\      const notes = notesEl.value.trim();
    \\
    \\      if (!business && !address) {
    \\        statusEl.textContent = "Enter a business name or street address.";
    \\        return;
    \\      }
    \\
    \\      let lngLat = selectedLngLat;
    \\      let finalAddress = address;
    \\
    \\      if (!lngLat) {
    \\        if (!address) {
    \\          statusEl.textContent = "Enter an address or click the map first.";
    \\          return;
    \\        }
    \\        statusEl.textContent = "Geocoding via OpenStreetMap...";
    \\        const geo = await geocodeAddress(address);
    \\        if (!geo) {
    \\          statusEl.textContent = "Address not found. Add city/state or click the map.";
    \\          return;
    \\        }
    \\        lngLat = [geo.lng, geo.lat];
    \\        if (!finalAddress) finalAddress = geo.matchedAddress;
    \\      }
    \\
    \\      const pin = {
    \\        id: Date.now().toString(36) + Math.random().toString(36).slice(2, 6),
    \\        business: business || "Unnamed Location",
    \\        address: finalAddress || `${lngLat[1].toFixed(5)}, ${lngLat[0].toFixed(5)}`,
    \\        price: price || "N/A",
    \\        notes,
    \\        lng: lngLat[0],
    \\        lat: lngLat[1]
    \\      };
    \\
    \\      statusEl.textContent = "Writing to pins.json...";
    \\      const res = await fetch("/api/pins", {
    \\        method: "POST",
    \\        headers: { "Content-Type": "application/json" },
    \\        body: JSON.stringify(pin)
    \\      });
    \\
    \\      if (res.ok) {
    \\        await loadPins();
    \\        map.flyTo({ center: [pin.lng, pin.lat], zoom: 15 });
    \\        bizEl.value = "";
    \\        addrEl.value = "";
    \\        priceEl.value = "";
    \\        notesEl.value = "";
    \\        coordsEl.value = "";
    \\        selectedLngLat = null;
    \\        statusEl.textContent = "Saved to pins.json!";
    \\      } else {
    \\        statusEl.textContent = "Failed to save pin.";
    \\      }
    \\    });
    \\
    \\    function renderMarkers() {
    \\      markers.forEach(m => m.remove());
    \\      markers = [];
    \\
    \\      pins.forEach(pin => {
    \\        const popupHtml = `
    \\          <div style="min-width:180px;">
    \\            <div style="font-weight:700;color:#60a5fa;font-size:14px;">${escapeHtml(pin.business)}</div>
    \\            <div style="color:#34d399;font-weight:700;margin:3px 0;">${escapeHtml(pin.price)}</div>
    \\            <div style="font-size:12px;color:#e5e7eb;">${escapeHtml(pin.address)}</div>
    \\            ${pin.notes ? `<div style="font-size:11px;color:#9ca3af;margin-top:4px;">${escapeHtml(pin.notes)}</div>` : ""}
    \\          </div>
    \\        `;
    \\        const marker = new maplibregl.Marker({ color: "#3b82f6" })
    \\          .setLngLat([pin.lng, pin.lat])
    \\          .setPopup(new maplibregl.Popup({ offset: 25 }).setHTML(popupHtml))
    \\          .addTo(map);
    \\        markers.push(marker);
    \\      });
    \\    }
    \\
    \\    function renderList() {
    \\      const q = searchEl.value.trim().toLowerCase();
    \\      const filtered = pins.filter(p =>
    \\        p.business.toLowerCase().includes(q) ||
    \\        p.address.toLowerCase().includes(q) ||
    \\        p.price.toLowerCase().includes(q) ||
    \\        p.notes.toLowerCase().includes(q)
    \\      );
    \\
    \\      listEl.innerHTML = filtered.map(p => `
    \\        <div class="card" data-id="${p.id}">
    \\          <div class="card-header">
    \\            <span class="biz">${escapeHtml(p.business)}</span>
    \\            <span class="price">${escapeHtml(p.price)}</span>
    \\          </div>
    \\          <div class="addr">${escapeHtml(p.address)}</div>
    \\          ${p.notes ? `<div class="notes">${escapeHtml(p.notes)}</div>` : ""}
    \\          <div style="margin-top:6px;text-align:right;">
    \\            <button class="danger" data-del="${p.id}">Delete</button>
    \\          </div>
    \\        </div>
    \\      `).join("");
    \\
    \\      listEl.querySelectorAll(".card").forEach(card => {
    \\        card.addEventListener("click", (e) => {
    \\          if (e.target.dataset.del) return;
    \\          const pin = pins.find(p => p.id === card.dataset.id);
    \\          if (pin) map.flyTo({ center: [pin.lng, pin.lat], zoom: 16 });
    \\        });
    \\      });
    \\
    \\      listEl.querySelectorAll("[data-del]").forEach(btn => {
    \\        btn.addEventListener("click", async () => {
    \\          await fetch(`/api/pins?id=${encodeURIComponent(btn.dataset.del)}`, { method: "DELETE" });
    \\          await loadPins();
    \\        });
    \\      });
    \\    }
    \\
    \\    document.getElementById("exportBtn").addEventListener("click", () => {
    \\      const geojson = {
    \\        type: "FeatureCollection",
    \\        features: pins.map(p => ({
    \\          type: "Feature",
    \\          geometry: { type: "Point", coordinates: [p.lng, p.lat] },
    \\          properties: {
    \\            id: p.id,
    \\            business: p.business,
    \\            address: p.address,
    \\            price: p.price,
    \\            notes: p.notes
    \\          }
    \\        }))
    \\      };
    \\      const blob = new Blob([JSON.stringify(geojson, null, 2)], { type: "application/geo+json" });
    \\      const a = document.createElement("a");
    \\      a.href = URL.createObjectURL(blob);
    \\      a.download = "marked-addresses.geojson";
    \\      a.click();
    \\    });
    \\
    \\    searchEl.addEventListener("input", renderList);
    \\
    \\    function escapeHtml(str) {
    \\      return String(str).replace(/[&<>"']/g, s => ({
    \\        "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
    \\      }[s]));
    \\    }
    \\
    \\    loadPins();
    \\  </script>
    \\</body>
    \\</html>
;
