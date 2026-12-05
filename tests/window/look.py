"""Measures how text sits in its box on a screenshot, for the window tests."""
import numpy as np


def text_offset(shot, origin, hit, fx=(0.2, 0.8), pad=3):
    """How far below its box's middle the text in a button sits, in pixels (negative: above).

    `hit` is the button's place as the window reports it; `fx` the share of its width the words
    take (so edges and icons stay out); `pad` rows are left out at the top and bottom (borders).
    Ink is whatever differs strongly from the box's own colour (its median)."""
    x0 = int(origin[0] + hit["x"] + hit["w"] * fx[0])
    x1 = int(origin[0] + hit["x"] + hit["w"] * fx[1])
    y0 = int(round(origin[1] + hit["y"]))
    y1 = int(round(origin[1] + hit["y"] + hit["h"]))
    region = shot[y0 + pad:y1 - pad, x0:x1, :3].astype(np.float32).mean(axis=2)
    diff = np.abs(region - np.median(region))
    rows = np.nonzero((diff > 0.5 * diff.max()).any(axis=1))[0]
    if len(rows) == 0:
        return None
    ink_middle = (rows.min() + rows.max()) / 2 + pad
    box_middle = (y1 - y0 - 1) / 2
    return float(ink_middle - box_middle)


def centred(offset, most=0.75):
    return offset is not None and abs(offset) <= most
