import type { Page } from "@playwright/test";
import { createBdd } from "playwright-bdd";
import { expect, test } from "../fixtures";

const { Given, When, Then } = createBdd(test);

async function testSignIn(page: Page, email: string) {
  await page.goto("/me");
  await page.locator("#test-email").fill(email);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
}

When("they sign in on the website with test sign-in", async ({ page, world }) => {
  await testSignIn(page, world.users.listener);
  await expect(page.getByText(`Signed in as ${world.users.listener}`)).toBeVisible();
});

Given("they're signed in on the website", async ({ page, world }) => {
  await testSignIn(page, world.users.listener);
  await expect(page.getByText(`Signed in as ${world.users.listener}`)).toBeVisible();
});

When("{string} tries test sign-in on the website", async ({ page }, email: string) => {
  await testSignIn(page, email);
});

Then("their Up Next on the website lists {string} then {string}", async ({ page }, a: string, b: string) => {
  const upNext = page.locator("section").filter({ has: page.getByRole("heading", { name: /^Up Next/ }) });
  await expect(upNext.locator("ul.list li")).toHaveCount(2);
  await expect(upNext.locator("ul.list li").nth(0)).toContainText(a);
  await expect(upNext.locator("ul.list li").nth(1)).toContainText(b);
});

Then("their shows on the website include {string}", async ({ page }, show: string) => {
  await expect(page.locator("ul.shows")).toContainText(show);
});

When("they sign out on the website", async ({ page }) => {
  await page.getByRole("button", { name: "Sign out" }).click();
});

Then("their Up Next isn't on the page", async ({ page }) => {
  await expect(page.getByRole("heading", { name: /^Up Next/ })).toHaveCount(0);
  await expect(page.getByText("Sunrise in A")).toHaveCount(0);
});

Then("the website says Poddle is invite-only", async ({ page }) => {
  await expect(page.locator(".testsignin .error")).toContainText("invite-only");
});

When("they delete their account on the website", async ({ page }) => {
  await page.getByRole("button", { name: "Delete account" }).click();
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByRole("button", { name: "Delete my account" }).click();
});

Given("deletion replies cannot reach this tab", async ({ page, world }) => {
  world.memo.deletionReplyLost = "0";
  world.memo.allowReceipt = "0";
  await page.routeWebSocket(/\/api\/[^/]+\/sync/, socket => {
    const server = socket.connectToServer();
    const deleting = new Set<number>();
    socket.onMessage(message => {
      const request = JSON.parse(message.toString()) as { type: string; udfPath?: string; requestId: number };
      if (request.type === "Mutation" && request.udfPath === "users:deleteAccount") deleting.add(request.requestId);
      server.send(message);
    });
    server.onMessage(message => {
      const response = JSON.parse(message.toString()) as { type: string; requestId: number; success?: boolean };
      if (response.type === "MutationResponse" && deleting.has(response.requestId) && response.success) {
        world.memo.deletionReplyLost = "1";
        return;
      }
      socket.send(message);
    });
  });
  await page.route("**/api/query", async route => {
    const query = route.request().postDataJSON() as { path?: string };
    if (query.path === "users:deletionReceipt" && world.memo.allowReceipt !== "1") await route.abort();
    else await route.continue();
  });
});

When("they reload after deletion committed without its reply", async ({ page, world }) => {
  await expect.poll(() => world.memo.deletionReplyLost).toBe("1");
  await expect.poll(async () => (await world.call<{ exists: boolean }>("user", { email: world.users.listener })).exists).toBe(false);
  world.memo.allowReceipt = "1";
  await page.reload();
});

Then("the website says their account is deleted", async ({ page, world }) => {
  await expect(page.getByText("Your account's deleted")).toBeVisible();
  await expect(page).toHaveURL(/\/\?deleted=1$/);
  if (world.memo.deletionReplyLost === "1") await page.screenshot({ path: "e2e/.runtime/deletion-recovered-web.png" });
});

Then("the listener has no account any more", async ({ world }) => {
  await expect.poll(async () => (await world.call<{ exists: boolean }>("user", { email: world.users.listener })).exists).toBe(false);
});

When("their session ends while the tab is still open", async ({ page, world }) => {
  // Everything the tab's session stood on goes (as when a deploy resets things or
  // the account goes elsewhere), and the tab only notices on its next refresh.
  await page.clock.install();
  await world.call("reset");
  await page.clock.fastForward("05:00");
});

When("they delete their account on another device", async ({ world }) => {
  await world.call("deleteAccount", { email: world.users.listener });
});

Then("their old shows are gone from the website", async ({ page }) => {
  await expect(page.getByText("No shows yet. Subscribe to some in the app.")).toBeVisible();
  await expect(page.locator("ul.shows li")).toHaveCount(0);
});
