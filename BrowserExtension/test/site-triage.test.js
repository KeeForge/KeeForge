import test from 'node:test';
import assert from 'node:assert/strict';
import { markdown, summarize, triage } from '../tools/site-sweep/triage.mjs';
const ok = { verdict: 'pass' }, step = { verdict: 'partial', reason: 'only the username step can be reached without submitting' }, bad = { verdict: 'fail', reason: 'no key button on the password field' };
const wall = { verdict: 'blocked', reason: 'bot check or refusal: HTTP 403' }, broken = { verdict: 'fail', reason: 'harness error: Chrome exited', harnessError: true }, slow = { verdict: 'fail', reason: 'timed out: no result within 120 s' };
test('only a repeated failure that the reference build does not have is a regression', () => {
  for (const [visits, state] of [
    [{ first: ok }, 'works'], [{ first: step }, 'works'], [{ first: bad, again: ok }, 'works'],
    [{ first: bad, again: bad, reference: step }, 'regression'], [{ first: bad, again: bad, reference: bad }, 'site-changed'],
    [{ first: bad, again: bad, reference: wall }, 'unclear'], [{ first: bad, again: wall }, 'unclear'], [{ first: bad, again: bad }, 'unclear'],
    [{ first: wall }, 'not-checked'], [{ first: broken }, 'not-checked'], [{ first: slow }, 'not-checked'], [{}, 'not-checked']
  ]) assert.equal(triage(visits).state, state, JSON.stringify(visits));
});
test('a site that is not checked is reported only the second time, a problem at once, and a browser that checked nothing always', () => {
  const works = { state: 'works' }, missed = { state: 'not-checked', why: 'HTTP 403' }, regression = { state: 'regression', why: 'broken' };
  assert.equal(summarize({ chrome: { a: works, b: missed } }).attention, false);
  assert.equal(summarize({ chrome: { a: works, b: missed } }, { chrome: { b: works }, firefox: { b: missed } }).attention, false);
  assert.deepEqual(summarize({ chrome: { a: works, b: missed } }, { chrome: { b: missed } }).lost, [{ browser: 'chrome', site: 'b', why: 'HTTP 403' }]);
  assert.deepEqual(summarize({ chrome: { a: works, b: regression } }).problems.map(p => p.site), ['b']);
  assert.equal(summarize({ firefox: { a: missed, b: missed } }).problems[0].why, 'no site could be checked');
});
test('the report names the sites and says whose change broke them', () => {
  const results = { chrome: { a: { state: 'regression', why: 'no key button' }, b: { state: 'works' } } };
  const text = markdown({ candidate: 'main', reference: '2.0.0', versions: { chrome: 'Chrome/1' }, names: { a: 'Alpha' }, skipped: { chrome: ['c'] } }, summarize(results));
  assert.match(text, /\| chrome \| 1 \| 1 \| 0 \| 0 \| 1 \|/); assert.match(text, /The extension broke this[^\n]*\n\n- \*\*Alpha\*\* \(chrome\): no key button/);
});
