// The site's row renderer lives in the page world. Only return IDs for the rendered recording.
(() => {
  if (location.hostname !== "music.youtube.com" || location.protocol !== "https:") return;
  const mix = /^RD[\w-]{1,254}$/;
  const normalize = value => (value || "").replace(/\s+/g, " ").trim();
  const label = value => normalize(value?.runs?.map(run => run.text).join("") || value?.simpleText);
  const chipList = chip => chip?.data?.navigationEndpoint?.queueUpdateCommand?.fetchContentsCommand?.watchEndpoint?.playlistId;
  window.addEventListener("multimusic-read-radio", ({ target: row }) => {
    const queue = row?.closest?.("ytmusic-player-queue");
    if (!queue || !row.matches("ytmusic-player-queue-item") || !row.data) return;
    const url = new URL(location.href);
    let video = url.searchParams.get("v"), listed = url.searchParams.get("list");
    // From a minimised player YouTube can play a song while the page shows another address; the player names it.
    if (url.pathname !== "/watch") {
      const player = row.closest("ytmusic-player-page") && document.getElementById("movie_player");
      video = player?.getVideoData?.()?.video_id;
      listed = player?.getPlaylistId?.() || null;
    }
    // A single song opens without a list, or with its own radio; YouTube follows it with that song's automix.
    const own = "RDAMVM" + video;
    const automix = /^[\w-]{11}$/.test(video || "") && [null, own].includes(listed) ? own : null;
    const pageList = listed || automix;
    if (!/^[\w-]{11}$/.test(video || "") || !mix.test(pageList || "")) return;
    const data = row.data, watch = data.navigationEndpoint?.watchEndpoint;
    const play = row.querySelector("ytmusic-play-button-renderer")?.data?.playNavigationEndpoint?.watchEndpoint;
    if (!watch || !play || !data.title || !data.shortBylineText || !data.lengthText) return;
    const result = "data-multimusic-radio";
    row.setAttribute(result, "invalid");
    // The started song itself carries no list; only it may stand at the head of the automix.
    const started = automix && data.videoId === video && watch.playlistId == null && play.playlistId == null;
    const list = started ? automix : watch.playlistId;
    // Without a list, the rows after the song are YouTube's Autoplay suggestions.
    if (automix && !listed && row.closest("#automix-contents")) {
      const toggle = row.closest("ytmusic-player-page")?.querySelector("tp-yt-paper-toggle-button#automix");
      if (toggle && toggle.getAttribute("aria-pressed") !== "true") return;
    }
    if (!/^[\w-]{11}$/.test(data.videoId || "") || watch?.videoId !== data.videoId || play?.videoId !== data.videoId ||
        !mix.test(list || "") || (started ? play.playlistId != null : play.playlistId !== watch.playlistId)) return;
    for (const [selector, value] of [[".song-title", data.title], [".byline", data.shortBylineText], [".duration", data.lengthText]]) {
      const rendered = normalize(row.querySelector(selector)?.textContent);
      if (!rendered || rendered !== label(value)) return;
    }
    const active = queue.querySelector('ytmusic-chip-cloud-chip-renderer [role="tab"][aria-selected="true"]')?.closest("ytmusic-chip-cloud-chip-renderer");
    const refinement = active ? chipList(active) : pageList;
    if (!mix.test(refinement || "") || (active && active.data?.isSelected !== true) ||
        (list !== pageList && list !== refinement) ||
        (refinement !== pageList && ![...queue.querySelectorAll("ytmusic-chip-cloud-chip-renderer")].some(chip => chipList(chip) === pageList))) return;
    row.setAttribute(result, [data.videoId, list, refinement].join(" "));
  }, true);
})();
