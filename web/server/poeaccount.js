'use strict';
// Path of Exile account sign-in and character download, done the way PoB does it (src/Classes/PoEAPI.lua,
// src/LaunchServer.lua): OAuth 2 authorization code grant with PKCE, PoB's public client "pob", and a
// one-shot callback listener on localhost:49082-49084, the redirect URIs PoB uses for that client.
// API reference: https://www.pathofexile.com/developer/docs/authorization and .../docs/reference
//
// Differences from PoB, all on the safe side:
// - PKCE verifier and state come from crypto.randomBytes (PoB seeds math.random with os.time()).
// - Only the scopes character import needs are requested (PoB also asks for account:leagues and account:trade).
// - The callback page escapes the error text it shows (PoB's LaunchServer inserts it into the HTML as is).
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

const CLIENT_ID = 'pob';
const SCOPES = ['account:profile', 'account:characters']; // verify this: a subset of PoB's registered scopes
const CALLBACK_PORTS = [49082, 49083, 49084];
const AUTHORIZE_URL = 'https://www.pathofexile.com/oauth/authorize';
const TOKEN_URL = 'https://www.pathofexile.com/oauth/token';
const API_URL = 'https://api.pathofexile.com';
const REALM = 'poe2';
const LOGIN_TIMEOUT_MS = 120000;
const FETCH_TIMEOUT_MS = 20000;
const MAX_RESPONSE_BYTES = 8 * 1024 * 1024;

const b64url = (buf) => buf.toString('base64url');

function createAccount({ stateDir, pobVersion, onChange }) {
  const tokenFile = path.join(stateDir, 'poe-account.json');
  // GGG asks for an identifiable User-Agent; PoB sends "Path of Building/<version>" (src/Launch.lua:284).
  const userAgent = `Path of Building/${pobVersion} (PoBrowser2)`;
  let tokens = readTokens();
  let login = null; // { server, state, verifier, redirectUri, timer }
  let blockedUntil = 0; // after a 429, no API request until then (Retry-After)
  let knownNames = new Set(); // character names from the last list; only these are fetched
  let generation = 0; // bumped by sign-in and sign-out: a token response that arrives after either is dropped
  let refreshing = null; // one refresh at a time

  function readTokens() {
    try {
      const t = JSON.parse(fs.readFileSync(tokenFile, 'utf8'));
      return t && typeof t.accessToken === 'string' ? t : null;
    } catch { return null; }
  }
  function saveTokens(t) {
    tokens = t;
    if (!t) { fs.rmSync(tokenFile, { force: true }); return; }
    // Bearer and refresh tokens at rest: owner-only file in the owner-only .state directory.
    fs.writeFileSync(tokenFile, JSON.stringify(t), { mode: 0o600 });
    fs.chmodSync(tokenFile, 0o600);
  }
  function status() {
    return {
      signedIn: !!tokens,
      username: tokens ? tokens.username || null : null,
      loginPending: !!login,
      refreshExpired: !!tokens && tokens.refreshExpiresAt && tokens.refreshExpiresAt < Date.now(),
    };
  }

  async function postForm(url, fields) {
    const body = Object.entries(fields).map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&');
    const res = await fetch(url, {
      method: 'POST', body, redirect: 'error', signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      headers: { 'Content-Type': 'application/x-www-form-urlencoded', 'User-Agent': userAgent, Accept: 'application/json' },
    });
    const text = await readLimited(res);
    let json = null;
    try { json = JSON.parse(text); } catch { /* reported below */ }
    if (res.status !== 200 || !json) {
      const why = json && (json.error_description || json.error);
      const err = new Error(`pathofexile.com refused the sign-in (${res.status}${why ? `: ${String(why).slice(0, 200)}` : ''})`);
      err.status = res.status;
      throw err;
    }
    return json;
  }

  function tokensFrom(json, previous) {
    if (typeof json.access_token !== 'string' || !json.access_token) throw new Error('pathofexile.com sent no access token');
    const now = Date.now();
    return {
      accessToken: json.access_token,
      refreshToken: typeof json.refresh_token === 'string' ? json.refresh_token : previous && previous.refreshToken,
      expiresAt: now + (Number(json.expires_in) > 0 ? Number(json.expires_in) : 3600) * 1000,
      // Public clients: refresh tokens last 7 days (developer docs, Authorization > Client types).
      refreshExpiresAt: json.refresh_token ? now + 7 * 24 * 3600 * 1000 : previous && previous.refreshExpiresAt,
      username: typeof json.username === 'string' ? json.username.slice(0, 64) : previous && previous.username,
    };
  }

  function refresh() {
    refreshing = refreshing || doRefresh().finally(() => { refreshing = null; });
    return refreshing;
  }
  async function doRefresh() {
    if (!tokens || !tokens.refreshToken) { saveTokens(null); throw new Error('not signed in to pathofexile.com'); }
    const gen = generation;
    let json;
    try {
      json = await postForm(TOKEN_URL, { client_id: CLIENT_ID, grant_type: 'refresh_token', refresh_token: tokens.refreshToken });
    } catch (e) {
      // Only a refused refresh token ends the sign-in; a network error or 5xx keeps it for the next try.
      if (gen === generation && (e.status === 400 || e.status === 401)) {
        saveTokens(null);
        onChange(status());
        throw new Error(`sign-in expired, sign in again (${e.message})`);
      }
      throw e;
    }
    if (gen !== generation) throw new Error('signed out meanwhile');
    saveTokens(tokensFrom(json, tokens));
  }

  async function apiGet(endpoint, retried = false) {
    if (!tokens) throw new Error('not signed in to pathofexile.com');
    const wait = Math.ceil((blockedUntil - Date.now()) / 1000);
    if (wait > 0) throw new Error(`pathofexile.com asked to slow down; try again in ${wait} s`);
    if (tokens.expiresAt - 60000 < Date.now()) await refresh();
    const res = await fetch(API_URL + endpoint, {
      redirect: 'error', signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      headers: { Authorization: `Bearer ${tokens.accessToken}`, 'User-Agent': userAgent, Accept: 'application/json' },
    });
    if (res.status === 401 && !retried) { // like PoB: one retry with a refreshed token
      res.body?.cancel().catch(() => {});
      await refresh();
      return apiGet(endpoint, true);
    }
    if (res.status === 429) {
      res.body?.cancel().catch(() => {});
      const after = Number(res.headers.get('retry-after'));
      blockedUntil = Date.now() + (after > 0 ? Math.min(after, 3600) : 60) * 1000;
      throw new Error(`pathofexile.com asked to slow down; try again in ${Math.ceil((blockedUntil - Date.now()) / 1000)} s`);
    }
    if (res.status !== 200) {
      res.body?.cancel().catch(() => {});
      throw new Error(`pathofexile.com answered ${res.status}${res.status === 404 ? ' (no such character)' : ''}`);
    }
    return readLimited(res);
  }

  async function readLimited(res) {
    if (Number(res.headers.get('content-length')) > MAX_RESPONSE_BYTES) {
      res.body?.cancel().catch(() => {});
      throw new Error('pathofexile.com sent too much data');
    }
    const chunks = [];
    let size = 0;
    for await (const chunk of res.body) {
      size += chunk.length;
      if (size > MAX_RESPONSE_BYTES) throw new Error('pathofexile.com sent too much data');
      chunks.push(chunk);
    }
    return Buffer.concat(chunks).toString('utf8');
  }

  // ------------------------------------------------------------ sign-in
  function endLogin() {
    if (!login) return;
    clearTimeout(login.timer);
    login.server.close();
    login = null;
  }

  function page(ok, message) {
    const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
    return `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>PoBrowser2 sign-in</title></head>
<body style="font-family:sans-serif;background:#121212;color:#eee;display:flex;justify-content:center;padding-top:20vh">
<div><h1 style="color:${ok ? '#4caf50' : '#e57373'}">${ok ? 'Signed in' : 'Sign-in failed'}</h1><p>${esc(message)}</p></div></body></html>`;
  }

  async function handleCallback(req, res, attempt) {
    const reply = (code, html) => {
      res.writeHead(code, {
        'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer',
        'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'", 'X-Frame-Options': 'DENY',
      });
      res.end(html);
    };
    const host = req.headers.host || '';
    if (req.method !== 'GET' || (host !== `localhost:${attempt.port}` && host !== `127.0.0.1:${attempt.port}`)) {
      res.writeHead(404); res.end(); return;
    }
    const url = new URL(req.url, `http://localhost:${attempt.port}`);
    const q = url.searchParams;
    // Other software sometimes probes new sockets: ignore requests that aren't the OAuth redirect (as PoB does).
    if (!q.has('code') && !q.has('error')) { res.writeHead(404); res.end(); return; }
    if (login !== attempt) { reply(410, page(false, 'This sign-in attempt is no longer active. Start it again in PoBrowser2.')); return; }
    const state = Buffer.from(q.get('state') || '');
    const expected = Buffer.from(attempt.state);
    if (state.length !== expected.length || !crypto.timingSafeEqual(state, expected)) {
      // Not this attempt's redirect (e.g. an older sign-in tab): leave the live attempt running.
      reply(400, page(false, 'This sign-in response belongs to an older attempt. Use the newest pathofexile.com tab, or start the sign-in again in PoBrowser2.'));
      return;
    }
    if (q.has('error')) {
      const why = `${q.get('error')}${q.get('error_description') ? `: ${q.get('error_description')}` : ''}`.slice(0, 300);
      endLogin();
      onChange({ ...status(), error: `sign-in refused: ${why}` });
      reply(400, page(false, why));
      return;
    }
    const code = q.get('code');
    endLogin();
    const gen = generation;
    try {
      const json = await postForm(TOKEN_URL, {
        client_id: CLIENT_ID, grant_type: 'authorization_code', code, redirect_uri: attempt.redirectUri,
        scope: SCOPES.join(' '), code_verifier: attempt.verifier,
      });
      if (gen !== generation) throw new Error('signed out or restarted the sign-in meanwhile');
      saveTokens(tokensFrom(json, null));
      knownNames = new Set();
      onChange(status());
      reply(200, page(true, 'You can close this tab and go back to PoBrowser2.'));
    } catch (e) {
      onChange({ ...status(), error: e.message });
      reply(502, page(false, e.message));
    }
  }

  function listen(attempt) {
    return new Promise((resolve, reject) => {
      const tryPort = (i) => {
        if (i >= CALLBACK_PORTS.length) return reject(new Error(`ports ${CALLBACK_PORTS.join(', ')} are all in use (is Path of Building signing in right now?)`));
        const server = http.createServer((req, res) => {
          handleCallback(req, res, attempt).catch(() => { if (!res.headersSent) { res.writeHead(500); res.end(); } });
        });
        server.once('error', (e) => (e.code === 'EADDRINUSE' ? tryPort(i + 1) : reject(e)));
        // The redirect URI says "localhost"; browsers fall back to IPv4 when ::1 refuses. # verify this
        server.listen(CALLBACK_PORTS[i], '127.0.0.1', () => { attempt.port = CALLBACK_PORTS[i]; resolve(server); });
      };
      tryPort(0);
    });
  }

  async function startLogin() {
    endLogin();
    generation++;
    const attempt = { state: crypto.randomBytes(16).toString('hex'), verifier: b64url(crypto.randomBytes(32)) };
    attempt.server = await listen(attempt);
    attempt.redirectUri = `http://localhost:${attempt.port}`;
    attempt.timer = setTimeout(() => {
      if (login === attempt) { endLogin(); onChange({ ...status(), error: 'sign-in timed out; start it again' }); }
    }, LOGIN_TIMEOUT_MS);
    attempt.timer.unref();
    endLogin(); // another sign-in may have started while this one was binding its port
    login = attempt;
    const challenge = b64url(crypto.createHash('sha256').update(attempt.verifier).digest());
    const authUrl = `${AUTHORIZE_URL}?client_id=${CLIENT_ID}&response_type=code&scope=${SCOPES.map(encodeURIComponent).join('%20')}`
      + `&state=${attempt.state}&redirect_uri=${encodeURIComponent(attempt.redirectUri)}&code_challenge=${challenge}&code_challenge_method=S256`;
    onChange(status());
    return { authUrl, timeoutSec: LOGIN_TIMEOUT_MS / 1000 };
  }

  function logout() {
    generation++;
    endLogin();
    saveTokens(null);
    knownNames = new Set();
    onChange(status());
    return status();
  }

  // ------------------------------------------------------------ characters
  async function characters() {
    const gen = generation;
    const text = await apiGet(`/character/${REALM}`);
    if (gen !== generation || !tokens) throw new Error('signed out meanwhile');
    let list;
    try { list = JSON.parse(text).characters; } catch { list = null; }
    if (!Array.isArray(list)) throw new Error('unexpected character list from pathofexile.com');
    const out = list.filter((c) => c && typeof c.name === 'string' && c.name.length <= 64).map((c) => ({
      name: c.name,
      class: typeof c.class === 'string' ? c.class.slice(0, 64) : '?',
      level: Number.isFinite(c.level) ? c.level : 0,
      league: typeof c.league === 'string' ? c.league.slice(0, 100) : '?',
    }));
    knownNames = new Set(out.map((c) => c.name));
    return { characters: out };
  }

  // Returns the API response text for one character from the last list.
  async function character(name) {
    if (typeof name !== 'string' || !knownNames.has(name)) throw new Error('pick a character from the list (reload the list if it is new)');
    return apiGet(`/character/${REALM}/${encodeURIComponent(name)}`);
  }

  return { status, startLogin, logout, characters, character };
}

module.exports = { createAccount };
