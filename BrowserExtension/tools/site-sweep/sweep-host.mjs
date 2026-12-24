#!/usr/bin/env node
// Mock native host for the site sweep: tools/mock-host.mjs, but `matches` answers from entries.json by site.
// usage: sweep-host.mjs --control <dir> --entries <entries.json>   (mock-host.mjs reads --control)
// Matching is deliberately simple, because the app's real matcher is tested separately: an entry is offered when its URL
// has the page's registrable domain, and is `exact` when the host is also the same, ignoring a leading "www.".
import { readFileSync } from 'node:fs';
import { MockApp } from '../../test/mock-app.js';
import { sweepEntries, matchEntries } from './entries.mjs';

const entries = sweepEntries(JSON.parse(readFileSync(process.argv[process.argv.indexOf('--entries') + 1], 'utf8')));
MockApp.prototype.entriesFor = origin => matchEntries(entries, origin).map(({ entry, exact }) => ({
  entry: entry.id, db: entry.dbId, dbName: entry.db, title: entry.title, username: entry.username, hasTotp: false, exact
}));
MockApp.prototype.loginFor = request => { const { username, password } = entries.find(entry => entry.id === request.entry); return { username, password }; };
await import('../mock-host.mjs');
