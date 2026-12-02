import { clamp } from './model.js';

export const centered = { zoom: null, centerX: 0.5, centerY: 0.5 };

export function scaleFor(area, source) {
  return area.zoom ?? Math.min(1, area.width / source.sourceWidth, area.height / source.sourceHeight);
}

export function visiblePixels(area, source, alignPixels = true) {
  const scale = scaleFor(area, source);
  const width = Math.min(source.sourceWidth, area.width / scale);
  const height = Math.min(source.sourceHeight, area.height / scale);
  const left = clamp(area.centerX * source.sourceWidth - width / 2, 0, source.sourceWidth - width);
  const top = clamp(area.centerY * source.sourceHeight - height / 2, 0, source.sourceHeight - height);
  return {
    x: alignPixels && scale === 1 ? Math.round(left) : left,
    y: alignPixels && scale === 1 ? Math.round(top) : top,
    width, height, scale
  };
}

function focus(area, source, pixelX, pixelY) {
  const next = { ...area, centerX: pixelX / source.sourceWidth, centerY: pixelY / source.sourceHeight };
  const rect = visiblePixels(next, source, false);
  return {
    zoom: next.zoom, centerX: (rect.x + rect.width / 2) / source.sourceWidth,
    centerY: (rect.y + rect.height / 2) / source.sourceHeight
  };
}

export function pan(area, source, dx, dy) {
  const rect = visiblePixels(area, source, false);
  return focus(area, source, rect.x + rect.width / 2 - dx / rect.scale, rect.y + rect.height / 2 - dy / rect.scale);
}

export function zoomAt(area, source, wheelFactor, x, y) {
  const rect = visiblePixels(area, source, false);
  const minimum = Math.min(0.05, scaleFor({ ...area, zoom: null }, source));
  const zoom = clamp(rect.scale * wheelFactor, minimum, 16);
  if (zoom === rect.scale) return null;
  const adjustment = 1 / rect.scale - 1 / zoom;
  return focus({ ...area, zoom }, source,
    rect.x + rect.width / 2 + (x - area.width / 2) * adjustment,
    rect.y + rect.height / 2 + (y - area.height / 2) * adjustment);
}

export function inspectAt(area, source, x, y) {
  if (area.zoom !== null) return null;
  const rect = visiblePixels(area, source);
  const px = source.sourceWidth / 2 + (x - area.width / 2) / rect.scale;
  const py = source.sourceHeight / 2 + (y - area.height / 2) / rect.scale;
  if (px < 0 || py < 0 || px >= source.sourceWidth || py >= source.sourceHeight) return null;
  return focus({ ...area, zoom: 1 }, source, px, py);
}

export function covers(frame, area) {
  if (!frame) return false;
  const rect = visiblePixels(area, frame);
  const epsilon = 0.00001;
  return frame.sampleScale + epsilon >= Math.min(1, rect.scale) &&
    frame.x <= rect.x + epsilon && frame.y <= rect.y + epsilon &&
    frame.x + frame.pixelWidth + epsilon >= rect.x + rect.width &&
    frame.y + frame.pixelHeight + epsilon >= rect.y + rect.height;
}
