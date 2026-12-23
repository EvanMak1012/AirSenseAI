# Demo shells for the Airsence ESP32 station.
# Units are millimetres. Edit the SIZES block, then run:
#   py -3 3dprint\make_demos.py
#
# Print: PLA, 0.20 mm layers, 3 walls, 15% infill, no supports.
#   station-body  : bottom on the bed, open side up
#   station-lid   : flat plate on the bed, lip pointing up
#   pms-hood       : grille on the bed, open side up
#   desk-stand     : base on the bed

import math
import struct
import zlib
from pathlib import Path

OUT = Path(__file__).resolve().parent

# --- sizes that match the parts already on the bench ---
WALL = 2.4
BODY_W, BODY_D, BODY_H = 114.0, 50.0, 78.0
APRON_H = 18.0
PILLAR_W = 24.0          # leaves a 66 mm screen opening
SCREEN_OPEN_W = BODY_W - 2 * PILLAR_W
LIP_DROP = 14.0          # lid closes the top of the screen opening
LED_HOLES = ((42.0, 6.0, 6.0, 6.0), (54.0, 6.0, 6.0, 6.0), (66.0, 6.0, 6.0, 6.0))
# PMS5003 body is 50 x 38 x 21. Hood slips over one end.
PMS_W, PMS_H = 50.0, 38.0


def sub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def cross(a, b):
    return (
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    )


def dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def norm(v):
    length = math.sqrt(dot(v, v)) or 1.0
    return (v[0] / length, v[1] / length, v[2] / length)


def tri_normal(a, b, c):
    return norm(cross(sub(b, a), sub(c, a)))


class Mesh:
    def __init__(self):
        self.tris = []

    def facet(self, a, b, c, inside):
        n = tri_normal(a, b, c)
        if dot(n, sub(a, inside)) < 0:
            b, c = c, b
        self.tris.append((a, b, c))

    def face(self, corners, inside):
        a, b, c, d = corners
        self.facet(a, b, c, inside)
        self.facet(a, c, d, inside)

    def box(self, x, y, z, w, d, h):
        if w <= 0.05 or d <= 0.05 or h <= 0.05:
            return
        x2, y2, z2 = x + w, y + d, z + h
        v = [
            (x, y, z), (x2, y, z), (x2, y2, z), (x, y2, z),
            (x, y, z2), (x2, y, z2), (x2, y2, z2), (x, y2, z2),
        ]
        inside = ((x + x2) / 2, (y + y2) / 2, (z + z2) / 2)
        quads = (
            (0, 3, 2, 1), (4, 5, 6, 7),
            (0, 1, 5, 4), (3, 7, 6, 2),
            (0, 4, 7, 3), (1, 2, 6, 5),
        )
        for idxs in quads:
            self.face([v[i] for i in idxs], inside)

    def wedge(self, x, y, z, w, d, h):
        """Right-triangle prism. Tall face is at y+d, slope falls toward y."""
        if min(w, d, h) <= 0.05:
            return
        v = [
            (x, y, z), (x + w, y, z),
            (x, y + d, z), (x + w, y + d, z),
            (x, y + d, z + h), (x + w, y + d, z + h),
        ]
        inside = (x + w * 0.5, y + d * 0.66, z + h * 0.33)
        self.face([v[0], v[2], v[3], v[1]], inside)
        self.face([v[2], v[4], v[5], v[3]], inside)
        self.face([v[0], v[1], v[5], v[4]], inside)
        self.facet(v[0], v[4], v[2], inside)
        self.facet(v[1], v[3], v[5], inside)

    def save(self, path):
        path = Path(path)
        header = b"Airsence demo".ljust(80, b"\0")
        with path.open("wb") as handle:
            handle.write(header)
            handle.write(struct.pack("<I", len(self.tris)))
            for a, b, c in self.tris:
                n = tri_normal(a, b, c)
                handle.write(struct.pack("<12fH", *n, *a, *b, *c, 0))
        return len(self.tris)


def subtract(rect, hole):
    x, y, w, h = rect
    hx, hy, hw, hh = hole
    x2, y2 = x + w, y + h
    hx2, hy2 = hx + hw, hy + hh
    if hx2 <= x or hx >= x2 or hy2 <= y or hy >= y2:
        return [rect]
    ix1, iy1 = max(x, hx), max(y, hy)
    ix2, iy2 = min(x2, hx2), min(y2, hy2)
    pieces = []
    if ix1 > x:
        pieces.append((x, y, ix1 - x, h))
    if ix2 < x2:
        pieces.append((ix2, y, x2 - ix2, h))
    if iy1 > y:
        pieces.append((ix1, y, ix2 - ix1, iy1 - y))
    if iy2 < y2:
        pieces.append((ix1, iy2, ix2 - ix1, y2 - iy2))
    return [piece for piece in pieces if piece[2] > 0.05 and piece[3] > 0.05]


def panel_xz(mesh, x, y, z, w, d, h, holes):
    regions = [(x, z, w, h)]
    for hole in holes:
        nxt = []
        for region in regions:
            nxt.extend(subtract(region, hole))
        regions = nxt
    for rx, rz, rw, rh in regions:
        mesh.box(rx, y, rz, rw, d, rh)


def panel_xy(mesh, x, y, z, w, d, h, holes):
    regions = [(x, y, w, d)]
    for hole in holes:
        nxt = []
        for region in regions:
            nxt.extend(subtract(region, hole))
        regions = nxt
    for rx, ry, rw, rd in regions:
        mesh.box(rx, ry, z, rw, rd, h)


def panel_yz(mesh, x, y, z, w, d, h, holes):
    regions = [(y, z, d, h)]
    for hy, hz, hd, hh in holes:
        nxt = []
        for region in regions:
            nxt.extend(subtract(region, (hy, hz, hd, hh)))
        regions = nxt
    for ry, rz, rd, rh in regions:
        mesh.box(x, ry, rz, w, rd, rh)


def station_body():
    mesh = Mesh()
    t = WALL
    w, d, h = BODY_W, BODY_D, BODY_H
    # Floor, with a USB cable slot that opens through the back edge.
    panel_xy(mesh, 0, 0, 0, w, d, t, [(50, 38, 14, 14)])
    # Front apron and the two pillars. The screen opening runs to the top
    # so the print has no wide bridge; the lid lip closes it.
    panel_xz(mesh, 0, 0, 0, w, t, APRON_H + t, LED_HOLES)
    mesh.box(0, 0, APRON_H, PILLAR_W, t, h - APRON_H)
    mesh.box(w - PILLAR_W, 0, APRON_H, PILLAR_W, t, h - APRON_H)
    # Side vents sit toward the back, where the PMS5003 fan lives.
    vents = []
    z0 = 24.0
    for i in range(4):
        vents.append((30.0, z0 + i * 12.0, 3.0, 8.0))
    panel_yz(mesh, 0, t - 0.2, 0, t, d - 2 * t + 0.4, h, vents)
    panel_yz(mesh, w - t, t - 0.2, 0, t, d - 2 * t + 0.4, h, vents)
    # Back wall. The cable notch continues the floor slot.
    panel_xz(mesh, 0, d - t, 0, w, t, h, [(50, 0, 14, 12)])
    for fx, fy in ((6, 6), (w - 16, 6), (6, d - 16), (w - 16, d - 16)):
        mesh.box(fx, fy, -2.0, 10, 10, 2.2)
    return mesh


def station_lid():
    mesh = Mesh()
    t = WALL
    w, d = BODY_W, BODY_D
    # Plate on top of the body. GNSS window is large on purpose: the antenna
    # has to see the sky, and a closed roof is why the module stays dark.
    panel_xy(
        mesh, 0, -2.2, BODY_H, w, d + 2.2, t,
        [(43, 18, 30, 18), (16, 16, 10, 10)],
    )
    # Lip drops over the front and finishes the screen bezel.
    mesh.box(0, -2.2, BODY_H - LIP_DROP, w, t, LIP_DROP + t)
    # Skirt plugs into the open top. Stop short of the front so it misses the TFT.
    skirt_h = 5.0
    mesh.box(2.9, 4.0, BODY_H - skirt_h, 1.6, d - 8.0, skirt_h)
    mesh.box(w - 4.5, 4.0, BODY_H - skirt_h, 1.6, d - 8.0, skirt_h)
    mesh.box(4.0, d - 4.6, BODY_H - skirt_h, w - 8.0, 1.6, skirt_h)
    # Four low posts cradle a 25 mm patch antenna over the sky window.
    for px, py in ((38, 13), (74, 13), (38, 36), (74, 36)):
        mesh.box(px, py, BODY_H + t, 6, 6, 7)
    return mesh


def pms_hood():
    mesh = Mesh()
    clearance = 0.6
    wall = 1.8
    grille = 1.6
    depth = 12.0
    inner_w = PMS_W + clearance
    inner_h = PMS_H + clearance
    outer_w = inner_w + 2 * wall
    outer_h = inner_h + 2 * wall
    # Grille first, then a sleeve. Slots run across the short side so the
    # fan can breathe without the hood sucking its own exhaust back in.
    slots = []
    x = wall + 2.0
    while x + 2.4 < outer_w - wall - 1.0:
        slots.append((x, wall + 4.0, 2.2, inner_h - 8.0))
        x += 4.8
    panel_xy(mesh, 0, 0, 0, outer_w, outer_h, grille, slots)
    mesh.box(0, 0, grille, outer_w, wall, depth - grille)
    mesh.box(0, outer_h - wall, grille, outer_w, wall, depth - grille)
    mesh.box(0, wall, grille, wall, inner_h, depth - grille)
    mesh.box(outer_w - wall, wall, grille, wall, inner_h, depth - grille)
    return mesh


def desk_stand():
    mesh = Mesh()
    mesh.box(0, 0, 0, 106, 78, 3.5)
    mesh.wedge(0, 8, 3.5, 8, 64, 52)
    mesh.wedge(98, 8, 3.5, 8, 64, 52)
    # Lip keeps an 86 mm landscape TFT from sliding forward.
    mesh.box(10, 10, 3.5, 86, 8, 7)
    # Rail joins the tall ends so the two cheeks cannot splay.
    mesh.box(8, 64, 40, 90, 6, 8)
    return mesh


def save_png(path, pixels, width, height):
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        raw.extend(pixels[y * width * 3:(y + 1) * width * 3])
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")
    Path(path).write_bytes(png)


def render(meshes, path, width=1100, height=820):
    pts = [p for mesh in meshes for tri in mesh.tris for p in tri]
    mins = [min(p[i] for p in pts) for i in range(3)]
    maxs = [max(p[i] for p in pts) for i in range(3)]
    center = [(mins[i] + maxs[i]) / 2 for i in range(3)]
    yaw, pitch = math.radians(38), math.radians(24)
    cy, sy = math.cos(yaw), math.sin(yaw)
    cp, sp = math.cos(pitch), math.sin(pitch)

    def project(p):
        x, y, z = p[0] - center[0], p[1] - center[1], p[2] - center[2]
        xz = x * cy - y * sy
        yz = x * sy + y * cy
        y2 = yz * cp - z * sp
        z2 = yz * sp + z * cp
        return xz, -z2, y2

    projected = []
    for mesh in meshes:
        for a, b, c in mesh.tris:
            pa, pb, pc = project(a), project(b), project(c)
            n = tri_normal(a, b, c)
            light = max(0.18, dot(n, norm((0.35, -0.75, 0.55))))
            projected.append((pa, pb, pc, light, (pa[2] + pb[2] + pc[2]) / 3))
    xs = [p[0] for tri in projected for p in tri[:3]]
    ys = [p[1] for tri in projected for p in tri[:3]]
    span = max(max(xs) - min(xs), max(ys) - min(ys)) or 1
    scale = min(width, height) * 0.72 / span
    ox = width / 2 - (min(xs) + max(xs)) / 2 * scale
    oy = height / 2 - (min(ys) + max(ys)) / 2 * scale + 10

    buf = bytearray([231, 238, 242]) * (width * height)
    depth = [1e9] * (width * height)

    def put(x, y, z, color):
        if 0 <= x < width and 0 <= y < height and z < depth[y * width + x]:
            depth[y * width + x] = z
            i = (y * width + x) * 3
            buf[i:i + 3] = bytes(color)

    for pa, pb, pc, light, _ in sorted(projected, key=lambda item: -item[4]):
        pts2 = [pa, pb, pc]
        minx = max(0, int((min(p[0] for p in pts2) * scale + ox)))
        maxx = min(width - 1, int((max(p[0] for p in pts2) * scale + ox)) + 1)
        miny = max(0, int((min(p[1] for p in pts2) * scale + oy)))
        maxy = min(height - 1, int((max(p[1] for p in pts2) * scale + oy)) + 1)
        shade = int(214 * light + 28)
        color = (shade, shade, min(255, shade + 6))
        ax, ay = pa[0] * scale + ox, pa[1] * scale + oy
        bx, by = pb[0] * scale + ox, pb[1] * scale + oy
        cx, cy_ = pc[0] * scale + ox, pc[1] * scale + oy
        den = (by - cy_) * (ax - cx) + (cx - bx) * (ay - cy_)
        if abs(den) < 1e-6:
            continue
        for y in range(miny, maxy + 1):
            for x in range(minx, maxx + 1):
                w0 = ((by - cy_) * (x - cx) + (cx - bx) * (y - cy_)) / den
                w1 = ((cy_ - ay) * (x - cx) + (ax - cx) * (y - cy_)) / den
                w2 = 1 - w0 - w1
                if w0 >= 0 and w1 >= 0 and w2 >= 0:
                    put(x, y, w0 * pa[2] + w1 * pb[2] + w2 * pc[2], color)
    save_png(path, buf, width, height)


def main():
    parts = {
        "station-body": station_body(),
        "station-lid": station_lid(),
        "pms-hood": pms_hood(),
        "desk-stand": desk_stand(),
    }
    for name, mesh in parts.items():
        count = mesh.save(OUT / f"{name}.stl")
        render([mesh], OUT / f"preview-{name}.png")
        print(f"{name}.stl  triangles={count}")
    render([parts["station-body"], parts["station-lid"]], OUT / "preview-station.png")
    print("preview-station.png")


if __name__ == "__main__":
    main()
