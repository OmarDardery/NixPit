// Follow the theme chosen in Cockpit's own menu (light, dark or automatic).
(() => {
  const system = window.matchMedia("(prefers-color-scheme: dark)");
  const apply = style => {
    const choice = style || localStorage.getItem("shell:style") || "auto";
    document.documentElement.classList.toggle("dark", choice === "dark" || (choice === "auto" && system.matches));
  };
  apply();
  system.addEventListener("change", () => apply());
  window.addEventListener("storage", ev => { if (ev.key === "shell:style") apply(); });
  window.addEventListener("cockpit-style", ev => apply(ev.detail?.style));
})();
