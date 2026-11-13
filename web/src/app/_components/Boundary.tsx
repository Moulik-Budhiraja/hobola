"use client";

import { useQueryErrorResetBoundary } from "@tanstack/react-query";
import { TRPCClientError } from "@trpc/client";
import { usePathname } from "next/navigation";
import { Component, Suspense, useEffect } from "react";

import { Page } from "./Page";
import { Failed, Missing } from "./Problem";
import { PageSkeleton } from "./Skeleton";

/** Whether the server said there's no such thing for this person, as opposed to not answering. */
export function isMissing(error: unknown) {
  return (
    error instanceof TRPCClientError &&
    ["NOT_FOUND", "FORBIDDEN"].includes(
      (error.data as { code?: string } | undefined)?.code ?? "",
    )
  );
}

class ErrorBoundary extends Component<
  { children: React.ReactNode; onRetry: () => void },
  { error: unknown }
> {
  state = { error: null as unknown };

  static getDerivedStateFromError(error: unknown) {
    return { error: error ?? new Error("Failed") };
  }

  render() {
    const { error } = this.state;
    if (!error) return this.props.children;
    return (
      <Page>
        {isMissing(error) ? (
          <Missing />
        ) : (
          <Failed
            retry={() => {
              // Lets the queries that failed run again.
              this.props.onRetry();
              this.setState({ error: null });
            }}
          />
        )}
      </Page>
    );
  }
}

/**
 * Around each page: its skeleton while its data loads, and a message if the
 * server won't show it or didn't answer. A new page starts afresh.
 */
export function QueryBoundary({ children }: { children: React.ReactNode }) {
  const pathname = usePathname();
  const { reset } = useQueryErrorResetBoundary();
  return (
    <ErrorBoundary key={pathname} onRetry={reset}>
      <Suspense fallback={<PageSkeleton pathname={pathname} />}>
        {children}
      </Suspense>
    </ErrorBoundary>
  );
}

/** Sets the window title while a page shows. */
export function useTitle(title: string | undefined) {
  useEffect(() => {
    if (title) document.title = `${title} · Hobola`;
  }, [title]);
}
