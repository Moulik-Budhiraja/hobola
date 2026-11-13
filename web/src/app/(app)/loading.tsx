"use client";

import { usePathname } from "next/navigation";

import { PageSkeleton } from "~/app/_components/Skeleton";

/** Shown at once when a page the browser hasn't loaded yet is opened. */
export default function Loading() {
  return <PageSkeleton pathname={usePathname()} />;
}
