# Browser extension: 50-site login sweep

**Status:** run on 2026-12-22 and 23; results at the end. **Goal:** find where the extension's in-field button, menu and fill fail on the login pages people really use, with evidence good enough to fix each failure.

## What is tested

The 50 most visited US sites that have an account login, from one published US ranking (source and date recorded in `sites.json`). Adult sites, sites without a login, and second domains that share another entry's login page are skipped, and each skip is recorded.

For each site, in Chrome and in Firefox, on the live login page:

| Step | Check |
| --- | --- |
| load | The login form appears. Otherwise: `blocked` (bot check, CAPTCHA, region), `no-form` |
| detect | Every login field a person sees has a key button, and no unrelated field (search, newsletter) has one |
| place | The button is inside the field and does not cover the site's own control, or get covered |
| menu | A trusted click opens the menu; it stays open and fully visible |
| match | The menu lists this site's entry, and no other site's |
| fill | Choosing the row puts the right values in the right fields, and they are still there 1 s later (a framework can reset them) |
| accept | The page noticed: its floating label moved, its button became enabled |

Results are `pass`, `fail` (with the step), `partial` (the first step of a two-step sign-in passes; the password step cannot be reached), or `blocked`. A blocked site is not a pass and is never dropped from the totals.

## Limits kept on live sites

- Only made-up values that belong to no account. The login form is **never submitted**, and no account is created.
- The page is switched offline before the fill, and closed without going online again, so no filled value can leave the browser.
- CAPTCHAs and bot checks are not solved or worked around: no user-agent spoofing, no stealth patches. The site is recorded as `blocked`.
- Consent banners: decline if there is a decline button, otherwise leave them (a banner over the form is itself a finding).
- One visit at a time per site, with one retry for a timeout.

So the password step of two-step sign-ins, the save offer after a real login, and codes after a password are not covered live. Local copies of the relevant markup cover those where a finding needs it.

## Pieces

1. **`sites.json`**: rank, name, login URL, steps to reveal the form (at most a click), expected fields.
2. **Test databases**, generated from `sites.json` with `keepassxc-cli`, password `testpassword123`:
   - `sites-main.kdbx`: one entry per site, with the URL a user would have saved (often the home page, not the login host).
   - `sites-hard.kdbx`: two accounts on some sites, a title-only entry, look-alike domains that must not match, and a sibling subdomain that should be only a possible match.
3. **Sweep driver**: loads the shipped extension in a disposable browser profile and runs the table above. It reuses `chrome-cdp.mjs` and `e2e-driver.mjs`, and writes `results.jsonl` plus a screenshot per step.
4. **Report**: one row per site and browser, failures grouped by cause.

## Phases

1. **Pilot** on Instagram and Reddit, which are known to feel rough, to prove the driver reports what a person sees.
2. **Page sweep**: all 50 in both browsers on the Mac Studio, headless, with the mock host serving the same entries as the databases. This covers everything on the page side and needs no screen.
3. **App sweep**: the signed app with the real databases answers for all 50 login origins through the real host. This covers matching and release, which the mock cannot.
4. **Triage**: each failure is reproduced, traced to a line or a missing case, and reduced to a local test page where possible.

Fixes are separate changes, one per cause, each with a fixture test.

## Results

Headless Chrome 159 and Firefox 162 on the Mac Studio, all 50 sites, mock host. "Before" is the extension as shipped in 1.24.0. "After" is the last full run, at `4a9f04c1`; later commits were rechecked on the sites that can be reached.

| | Chrome before | Chrome after | Firefox before | Firefox after |
| --- | --- | --- | --- | --- |
| pass | 12 | 14 | 16 | 19 |
| partial | 11 | 14 | 20 | 23 |
| fail | 5 | 0 | 7 | 0 |
| blocked | 18 | 18 | 6 | 7 |
| no form | 4 | 4 | 1 | 1 |

The signed app offered the expected entries for all 50 login origins and released the right values for all 56 requests.

Fixed: the menu closing when focus moves the field (Bing, Home Depot, Google, Reddit), the key covering a show-password button (Nextdoor, Peacock), no key on a field known only by its label (Temu), a menu placed from the input instead of the drawn box, empty fields marked as errors, and a false error after a fill (New York Times).

Open:

- A saved home-page URL does not match the login host on eight sites (Bing, Microsoft 365, Zoom, Duo, Shop, Wikipedia, ESPN, and ChatGPT's password step), because matching compares registrable domains only. Decided on 2026-12-23: no list of related domains; add the login page as another URL of the entry.
- The key moves after a fill on some sites, when the site's own control appears.
- Target's newsletter field gets a key.
- Never exercised: the password step after a first step, real sign-ins, and sites that block automated browsers.

The menu was then made smaller, 280 by 160 instead of 320 by 264, and every reachable site visited again, with no fill failing. Sites where the open menu covers part of the form, before and after:

| Menu covers | Chrome, 28 sites | Firefox, 40 sites |
| --- | --- | --- |
| any of the submit button | 28, now 23 | 39, now 32 |
| all of the submit button | 7, now 1 | 11, now 1 |
| the password field | 14, now 14 | 19, now 19 |

With logins from two databases only one whole row fits, and on Google the second is out of view until the list is scrolled. On X the menu covers more of the Continue button than before.
