// Store links without the package name in them.
//
//   /functions/v1/app/client          -> App Store on iPhone/iPad, Google Play everywhere else
//   /functions/v1/app/owner           -> same, for the owner app
//   /functions/v1/app/<app>/android   -> always Google Play
//   /functions/v1/app/<app>/ios       -> always App Store
//
// Deployed with --no-verify-jwt so anyone can open the link.

const STORES: Record<string, { play: string; appStore: string }> = {
  client: {
    play: "https://play.google.com/store/apps/details?id=com.alnagar.washup",
    appStore: "https://apps.apple.com/app/id6826536000",
  },
  owner: {
    play: "https://play.google.com/store/apps/details?id=com.alnagar.washup.owner",
    appStore: "https://apps.apple.com/app/id6829429330",
  },
};

Deno.serve((req) => {
  const parts = new URL(req.url).pathname.split("/").filter(Boolean);
  const i = parts.indexOf("app");
  const [name = "client", platform] = parts.slice(i + 1);
  const app = STORES[name.toLowerCase()];
  if (!app) {
    return new Response("Not found. Use /app/client or /app/owner\n", { status: 404 });
  }

  let target: string;
  if (platform === "ios") target = app.appStore;
  else if (platform === "android") target = app.play;
  else {
    const ua = req.headers.get("user-agent") ?? "";
    target = /iPhone|iPad|iPod|Macintosh.*Mobile/i.test(ua) ? app.appStore : app.play;
  }

  return new Response(null, {
    status: 302,
    headers: { Location: target, "Cache-Control": "no-store" },
  });
});
