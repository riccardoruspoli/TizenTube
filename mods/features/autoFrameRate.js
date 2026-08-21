import { configRead } from "../config.js";

function attachToVideoPlayer() {
  const player = document.querySelector(".html5-video-player");
  const video = document.querySelector("video");
  if (!player) return setTimeout(attachToVideoPlayer, 500);

  player.addEventListener("onPlaybackStartExternal", () => {
    try {
      if (!window.location.href.includes("watch")) return;
      const statsForNerds = player.getStatsForNerds();

      const resolutionParts = statsForNerds.resolution.split("@");
      const pauseFor = configRead("autoFrameRatePauseVideoFor");

      if (resolutionParts.length === 2 && resolutionParts[0].includes("x")) {
        const fps = Number.parseFloat(resolutionParts[1]);
        if (Number.isNaN(fps)) return;
        if (
          configRead("autoFrameRate") &&
          window.h5vcc?.tizentube?.SetFrameRate
        ) {
          if (pauseFor > 0) {
            video.pause();
            setTimeout(() => {
              video.play();
            }, pauseFor);
          }
          window.h5vcc.tizentube.SetFrameRate(fps);
        }
      }
    } catch (e) {
      console.error("Error in auto frame rate handling:", e);
    }
  });

  window.addEventListener("hashchange", () => {
    if (window.location.href.indexOf("watch") > 0) {
      if (
        configRead("autoFrameRate") &&
        window.h5vcc?.tizentube?.SetFrameRate
      ) {
        window.h5vcc.tizentube.SetFrameRate(0);
      }
    }
  });
}

attachToVideoPlayer();
