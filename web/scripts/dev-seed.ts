// Local testing only: fills an empty, migrated database with people, spaces,
// folders and notes, and prints how to use the site as each person without
// Google sign-in. `DATABASE_URL=file:./dev.sqlite bun scripts/dev-seed.ts`
import { createClient } from "@libsql/client";

import { devDomain } from "./dev-domain";
import { samplePeople, seed } from "./seed";

const url = process.env.DATABASE_URL;
if (!url) throw new Error("DATABASE_URL is not set");
const domain = devDomain(samplePeople.map(([key]) => key));
const client = createClient({ url });
const seeded = await seed(client, domain);
client.close();
console.log("Seeded. To use the site as someone, open it, run their line in");
console.log("the browser's console, then reload.\n");
for (const user of Object.values(seeded.users)) {
  console.log(user.name);
  console.log(
    `  document.cookie = "authjs.session-token=${user.session}; path=/; max-age=2592000"`,
  );
  console.log(`  device token: ${user.token}`);
  console.log(`  phone token: ${user.phoneToken}\n`);
}
