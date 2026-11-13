"use client";

import { Page } from "~/app/_components/Page";
import { Failed } from "~/app/_components/Problem";

/** A page in the app that failed to render. The sidebar stays. */
export default function AppError({ reset }: { reset: () => void }) {
  return (
    <Page>
      <Failed retry={reset} />
    </Page>
  );
}
