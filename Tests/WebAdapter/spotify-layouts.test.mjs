import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";
import { fixture, element } from "./dom-fixture.mjs";

const origin = "https://open.spotify.com";
const first = "45vsoreF31oxkbKL9V7d3R";
const second = "5HR2slVri2Y9wyhSKDj9w6";
const third = "098ttCNmncrO4YvqWUNMvn";
const album = "2noRn2Aes5aoNVsU6iWThc";
const playlist = "37i9dQZF1E8LNeh11GW481";
const another = "0123456789ABCDEFGHIJKL";
const artistID = "4tZwfgrHOc3mvqYlEYSvVi";
const artist = () => element("a", { href: "/artist/" + artistID }, [], "Daft Punk");
const button = () => element("button", { "data-testid": "play-button", "aria-label": "Play" });
const title = (id, name) => element("a", { href: "/track/" + id }, [], name);
function row(id, name, extras = []) {
  return element("div", { "data-testid": "track-row", "data-encore-id": "listRow", role: "group" },
    [element("div", {}, [title(id, name), artist(), ...extras])]);
}
function collection(kind, id, label, tracks, identified = false) {
  const heading = element("h1", {}, [], label);
  const play = button();
  const control = element("div", { "data-testid": "entity-play-button" }, [play]);
  const header = element("header", {}, [element("div", {}, [heading, artist()]), control]);
  const rows = element("div", { role: "grid" }, tracks);
  const root = element("section", identified ? { "data-uri": "spotify:" + kind + ":" + id } : {}, [header, rows]);
  return { path: "/" + kind + "/" + id, root, header, heading, play, control, rows };
}
function detail(id, name) {
  const heading = element("h1", {}, [], name);
  const play = button();
  const control = element("div", { "data-testid": "entity-play-button" }, [play]);
  const header = element("header", {}, [heading, artist(), element("span", {}, [], "4:20"), control]);
  return { path: "/track/" + id, root: element("div", { "data-testid": "track-view" }, [header]), heading, header, play, control };
}
function search() {
  const label = element("span", { id: "listrow-title-" + second }, [], "Search result");
  const result = element("div", { role: "group", "aria-labelledby": label.id, "aria-label": "Search result" },
    [label, element("span", { "data-encore-id": "text" }, [], "Song • Daft Punk")]);
  return { path: "/search/song", root: element("div", { "data-testid": "search-page" }, [result]), target: result.children[1] };
}
const source = ["Continuation.js", "Spotify.js"].map(name =>
  readFileSync(new URL("../../Multimusic/Resources/" + name, import.meta.url), "utf8")).join("\n");
function mount(view) {
  const env = fixture([], { host: "open.spotify.com" });
  const main = element("main", {}, [view.root]);
  env.location.href = origin + view.path;
  env.document.body.appendChild(main);
  vm.runInNewContext(source, env);
  assert.equal(env.window.Multimusic.activate("probe", {
    ...env.snapshot, sourceID: first, sourceProvider: "spotify", playbackEnabled: false, revision: 1, deliveryId: 1
  }), true);
  env.messages.length = 0;
  return { ...env, main };
}
function route(env, view, replaceFrom = env.main.children[0]) {
  env.location.href = origin + view.path;
  env.dispatch("popstate", env.window);
  env.main.replaceChild(view.root, replaceFrom);
}
function selected(env, play) {
  env.messages.length = 0;
  assert.equal(env.dispatch("click", play).prevented, true);
  const selection = env.messages.find(message => message.type === "selection");
  assert.ok(selection, JSON.stringify(env.messages));
  return selection.tracks.map(track => [track.id, track.title, track.artist]);
}

test("fully redrawn track", () => {
  const old = detail(first, "Old title");
  const env = mount(old);
  env.location.href = origin + "/track/" + second;
  old.play.setAttribute("data-uri", "spotify:track:" + second);
  const fresh = detail(second, "New title");
  env.main.replaceChild(fresh.root, old.root);
  assert.deepEqual(selected(env, fresh.play), [[second, "New title", "Daft Punk"]]);
});

test("fully rendered track from search with no h1", () => {
  const old = search();
  const env = mount(old);
  const fresh = detail(second, "Search result");
  assert.equal(env.dispatch("click", old.target).prevented, true);
  assert.equal(env.location.href, origin + fresh.path);
  env.dispatch("popstate", env.window);
  env.main.replaceChild(fresh.root, old.root);
  assert.deepEqual(selected(env, fresh.play), [[second, "Search result", "Daft Punk"]]);
});

test("different track, identical title, visibly different artist", () => {
  const old = detail(first, "One More Time");
  const env = mount(old);
  const fresh = detail(second, "One More Time");
  fresh.header.querySelector("a").textContent = "Different Artist";
  fresh.play.setAttribute("data-uri", "spotify:track:" + second);
  route(env, fresh);
  assert.deepEqual(selected(env, fresh.play), [[second, "One More Time", "Different Artist"]]);
});

test("fully replaced playlist sharing only the first recording", () => {
  const old = collection("playlist", playlist, "Playlist A", [row(first, "Shared song"), row(second, "Old second song")]);
  const env = mount(old);
  const fresh = collection("playlist", another, "Playlist B", [row(first, "Shared song"), row(third, "Destination second song")]);
  route(env, fresh);
  assert.deepEqual(selected(env, fresh.play), [[first, "Shared song", "Daft Punk"], [third, "Destination second song", "Daft Punk"]]);
});

test("collection with reused H1 and genuinely new rows", () => {
  const old = collection("playlist", playlist, "Playlist A", [row(first, "Old first song")]);
  const env = mount(old);
  env.location.href = origin + "/album/" + album;
  env.dispatch("popstate", env.window);
  old.heading.textContent = "New album title";
  old.rows.replaceChild(row(second, "Destination first song"), old.rows.children[0]);
  assert.deepEqual(selected(env, old.play), [[second, "Destination first song", "Daft Punk"]]);
});

test("fully rendered album from search with no prior rows", () => {
  const old = search();
  const env = mount(old);
  const fresh = collection("album", album, "New album title", [row(second, "Destination first song")]);
  route(env, fresh);
  assert.deepEqual(selected(env, fresh.play), [[second, "Destination first song", "Daft Punk"]]);
});

test("back navigation restores original anonymous playlist", () => {
  const view = collection("playlist", playlist, "Restored playlist", [row(first, "Correct first song")]);
  const env = mount(view);
  env.location.href = origin + "/search/song";
  env.dispatch("popstate", env.window);
  const interim = search();
  env.main.replaceChild(interim.root, view.root);
  route(env, view);
  assert.deepEqual(selected(env, view.play), [[first, "Correct first song", "Daft Punk"]]);
});
