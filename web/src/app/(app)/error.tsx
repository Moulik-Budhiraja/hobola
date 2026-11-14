"use client";

import { useQueryErrorResetBoundary } from "@tanstack/react-query";

import { isMissing } from "~/app/_components/Boundary";
import { Page } from "~/app/_components/Page";
import { Failed, Missing } from "~/app/_components/Problem";

/**
 * A page in the app that failed to render. The sidebar stays. This catches a
 * page's failed queries before the layout's boundary does, so Try Again
 * lets them run again too.
 */
export default function AppError({
  error,
  reset,
}: {
  error: Error;
  reset: () => void;
}) {
  const queries = useQueryErrorResetBoundary();
  return (
    <Page>
      {isMissing(error) ? (
        <Missing />
      ) : (
        <Failed
          retry={() => {
            queries.reset();
            reset();
          }}
        />
      )}
    </Page>
  );
}
