// What a sweep's results mean for the check before each release (check.mjs). A site that fails is visited again, and then with the
// reference build of the extension: only a failure the reference does not have is the extension's own regression.
export const working = record => ['pass', 'partial'].includes(record?.verdict);
export const failing = record => record?.verdict === 'fail' && !record.harnessError && !/^timed out/.test(record.reason ?? '');
const why = record => record?.reason ?? 'no result';

// visits: { first, again, reference }, results.jsonl records of one site in one browser; the last two only after a failure.
export function triage({ first, again, reference }) {
  if (working(first)) return { state: 'works' };
  if (!failing(first)) return { state: 'not-checked', why: why(first) };
  if (working(again)) return { state: 'works', note: `failed once: ${why(first)}` };
  if (!failing(again)) return { state: 'unclear', why: `${why(first)}; the second visit gave no answer (${why(again)})` };
  if (working(reference)) return { state: 'regression', why: why(again) };
  if (failing(reference)) return { state: 'site-changed', why: why(again) };
  return { state: 'unclear', why: `${why(again)}; the reference build could not be compared (${why(reference)})` };
}

// results: { browser: { site: triage() } }, previous: the last report's results. Sites stop loading for a day now and
// then, so a site that is no longer checked counts only when the run before did not check it either.
export function summarize(results, previous = {}) {
  const problems = [], lost = [], counts = {};
  for (const [browser, sites] of Object.entries(results)) {
    counts[browser] = { works: 0, regression: 0, 'site-changed': 0, unclear: 0, 'not-checked': 0 };
    for (const [site, result] of Object.entries(sites)) {
      ++counts[browser][result.state];
      if (['regression', 'site-changed', 'unclear'].includes(result.state)) problems.push({ browser, site, ...result });
      if (result.state === 'not-checked' && previous[browser]?.[site]?.state === 'not-checked') lost.push({ browser, site, why: result.why });
    }
    // Every site failing to load is this Mac's or this browser's trouble, not the sites'.
    if (!counts[browser].works) problems.push({ browser, site: null, state: 'unclear', why: 'no site could be checked' });
  }
  return { problems, lost, counts, attention: problems.length + lost.length > 0 };
}

const MEANING = { regression: 'The extension broke this: the reference build still works there', 'site-changed': 'The site changed: the reference build fails there too', unclear: 'Not settled' };
export function markdown({ candidate, reference, versions, names, skipped }, { problems, lost, counts }) {
  const row = p => `- **${p.site ? names[p.site] ?? p.site : 'All sites'}** (${p.browser}): ${p.why}`;
  const lines = [`# Extension check on popular sites`, '', `Extension ${candidate}, compared with ${reference}. ${Object.values(versions).join(', ')}.`, '', '| | works | broken by the extension | site changed | unclear | not checked |', '| --- | --- | --- | --- | --- | --- |'];
  for (const [browser, c] of Object.entries(counts)) lines.push(`| ${browser} | ${c.works} | ${c.regression} | ${c['site-changed']} | ${c.unclear} | ${c['not-checked'] + (skipped[browser]?.length ?? 0)} |`);
  for (const state of Object.keys(MEANING)) { const list = problems.filter(p => p.state === state); if (list.length) lines.push('', `## ${MEANING[state]}`, '', ...list.map(row)); }
  if (lost.length) lines.push('', '## Not checked twice in a row', '', ...lost.map(row));
  return lines.join('\n') + '\n';
}
