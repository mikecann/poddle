// Whole-app stats from production, counts only (convex/adminStats.ts).

// A plugin's script has no Intl, so toLocaleString would leave the commas out.
const hours = (h) => `${h < 100 ? h.toFixed(1) : String(Math.round(h)).replace(/\B(?=(\d{3})+$)/g, ",")} h`;
const period = (p) => `${hours(p.liveHours)} · ${p.listens} play sessions · ${p.activeUsers} people listening`;

export async function read({ run }) {
  const s = JSON.parse(await run("overview"));
  return {
    summary: `${s.users} users, ${s.last7d.activeUsers} listening this week, ${hours(s.last7d.liveHours)} heard`,
    items: [
      { title: `${s.users} users`, detail: `${s.newUsers7d} new this week, ${s.newUsers30d} in 30 days`, icon: "person.2" },
      { title: "Last 7 days", detail: period(s.last7d), icon: "calendar" },
      { title: "Last 30 days", detail: period(s.last30d), icon: "calendar" },
      {
        title: `${hours(s.allTime.liveHours)} heard in Poddle`,
        detail: `Plus ${hours(s.allTime.importedHours)} imported from Overcast. ${s.allTime.listens} listens and ${s.allTime.completed} finished, imports included`,
        icon: "headphones",
      },
      { title: `${s.follows} follows`, detail: `Across ${s.shows} shows`, icon: "plus.circle" },
    ],
  };
}
