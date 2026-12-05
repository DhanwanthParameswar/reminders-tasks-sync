"""Writes the layered Liquid Glass app icon (App/AppIcon.icon) for Icon Composer / Xcode.

Two glass layers on an automatic blue gradient: a ring of sync arrows behind a checkmark.
Run: python3 scripts/make-icon.py
"""
import json, math, os

OUT = os.path.join(os.path.dirname(__file__), "..", "App", "AppIcon.icon")
C, R, W = 512.0, 290.0, 96.0          # centre, ring radius, stroke width (1024-pt canvas)

def pt(deg, r=R):
    a = math.radians(deg)
    # Mirrored horizontally so increasing angles run clockwise, like SF Symbols' sync arrows.
    return C - r * math.cos(a), C - r * math.sin(a)   # SVG y grows downward

def arrow_arc(start, end):
    """Arc from `start` to `end` degrees (counter-clockwise), arrowhead at `end`."""
    head = 30                                   # degrees of arc the head covers
    stop = end - head + 3                       # arc ends just inside the head's base, so no cap shows
    x0, y0 = pt(start); x1, y1 = pt(stop)
    large = 1 if (stop - start) % 360 > 180 else 0
    arc = f'<path d="M{x0:.1f},{y0:.1f} A{R},{R} 0 {large} 1 {x1:.1f},{y1:.1f}" fill="none" stroke="#fff" stroke-width="{W}" stroke-linecap="round"/>'
    # Arrowhead: triangle pointing along the tangent at `end`.
    base = end - head
    outer, inner, tip = pt(base, R + W * 0.95), pt(base, R - W * 0.95), pt(end, R)
    tri = "M{:.1f},{:.1f} L{:.1f},{:.1f} L{:.1f},{:.1f} Z".format(*outer, *tip, *inner)
    head_path = f'<path d="{tri}" fill="#fff" stroke="#fff" stroke-width="22" stroke-linejoin="round"/>'
    return arc + head_path

svg = lambda body: f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{body}</svg>\n'

ring = svg(arrow_arc(65, 210) + arrow_arc(245, 390))
check = svg('<path d="M378,520 L470,612 L656,414" fill="none" stroke="#fff" stroke-width="104" '
            'stroke-linecap="round" stroke-linejoin="round"/>')

os.makedirs(os.path.join(OUT, "Assets"), exist_ok=True)
open(os.path.join(OUT, "Assets", "ring.svg"), "w").write(ring)
open(os.path.join(OUT, "Assets", "check.svg"), "w").write(check)

def layer(name):
    return {"name": name, "image-name": f"{name}.svg", "glass": True, "hidden": False,
            "fill": {"solid": "srgb:1.00000,1.00000,1.00000,1.00000"},
            "position": {"scale": 1, "translation-in-points": [0, 0]}}

icon = {
    "color-space-for-untagged-svg-colors": "display-p3",
    "fill": {"automatic-gradient": "display-p3:0.04000,0.47000,1.00000,1.00000"},
    "groups": [
        {"name": "Check", "layers": [layer("check")], "hidden": False,
         "shadow": {"kind": "neutral", "opacity": 0.5},
         "translucency": {"enabled": True, "value": 0.4},
         "specular": True},
        {"name": "Ring", "layers": [layer("ring")], "hidden": False,
         "shadow": {"kind": "neutral", "opacity": 0.5},
         "translucency": {"enabled": True, "value": 0.5},
         "specular": True},
    ],
    "supported-platforms": {"circles": ["watchOS"], "squares": "shared"},
}
json.dump(icon, open(os.path.join(OUT, "icon.json"), "w"), indent=2)
print("wrote", os.path.normpath(OUT))
