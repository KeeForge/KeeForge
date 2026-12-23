// The pointer's way from where it last clicked to its next target, in steps a page sees as movement.
export const HAND_MS = 15, HAND_STEPS = 16;
export function handPath(from, to) {
  if (!from) return [];
  return Array.from({ length: HAND_STEPS }, (_, i) => (i + 1) / HAND_STEPS).map(part => ({ x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part }));
}
