"use client";

import { usePathname } from "next/navigation";
import { Component, Suspense, useEffect } from "react";

import { Page } from "./Page";

class ErrorBoundary extends Component<
  { children: React.ReactNode },
  { failed: boolean }
> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  render() {
    if (!this.state.failed) return this.props.children;
    return (
      <Page>
        <p className="text-text-2 pt-12 text-center">
          This doesn&apos;t exist, or you can&apos;t see it.
        </p>
      </Page>
    );
  }
}

/**
 * Around each page: an empty page while its data loads, and a message if the
 * server won't show it. A new page starts afresh.
 */
export function QueryBoundary({ children }: { children: React.ReactNode }) {
  const pathname = usePathname();
  return (
    <ErrorBoundary key={pathname}>
      <Suspense fallback={<Page>{null}</Page>}>{children}</Suspense>
    </ErrorBoundary>
  );
}

/** Sets the window title while a page shows. */
export function useTitle(title: string | undefined) {
  useEffect(() => {
    if (title) document.title = `${title} · Hobola`;
  }, [title]);
}
