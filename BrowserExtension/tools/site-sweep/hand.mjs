// The pointer's way from where it last clicked to its next target, in steps a page sees as movement.
export const HAND_MS = 15, HAND_STEPS = 16;
export function handPath(from, to) {
  if (!from) return [];
  return Array.from({ length: HAND_STEPS }, (_, i) => (i + 1) / HAND_STEPS).map(part => ({ x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part }));
}

// Evaluated in the menu: scrolls the row into the list's view and returns its middle and whether a click there reaches it.
const rowPoint = selector => `(() => {
  const row = document.querySelector(${JSON.stringify(selector)}), list = document.querySelector('#panel').getBoundingClientRect();
  let r = row.getBoundingClientRect();
  if (r.top < list.top || r.bottom > list.bottom) { document.querySelector('#panel').scrollTop += (r.top + r.bottom - list.top - list.bottom) / 2; r = row.getBoundingClientRect(); }
  const x = r.left + r.width / 2, y = r.top + r.height / 2;
  return { x, y, hit: row.contains(document.elementFromPoint(x, y)) };
})()`;
// Aims at a row of the open menu, in the coordinates of the page that holds it. Beside the row or the menu lies the site,
// whose submit button may be there, so any doubt is an error that ends the visit without a click.
export async function aimAtRow(browser, frame, selector) {
  const row = await browser.menuEval(frame, rowPoint(selector)), menu = await browser.call(frame.parent, 'menuFrame'), box = menu?.rect;
  const why = !row.hit ? 'the row is out of view in the menu' : !menu ? 'the menu has no known place' : !menu.uncovered || !menu.inViewport ? 'the menu is not wholly visible'
    : row.x < 0 || row.y < 0 || row.x >= box.width || row.y >= box.height ? 'the row lies outside the menu' : null;
  if (why) throw Object.assign(Error(`refused to click: ${why}`), { refusedClick: true });
  return { x: box.left + row.x, y: box.top + row.y };
}
export function needSameAim(before, now) {
  if (Math.hypot(now.x - before.x, now.y - before.y) > 1) throw Object.assign(Error('refused to click: the row moved'), { refusedClick: true });
}
