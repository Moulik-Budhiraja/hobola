"use client";

import { Failed } from "~/app/_components/Problem";

/** Any other page that failed to render. */
export default function RootError({ reset }: { reset: () => void }) {
  return <Failed retry={reset} standalone />;
}
