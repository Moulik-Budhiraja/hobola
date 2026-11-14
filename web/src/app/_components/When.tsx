"use client";

import { useEffect, useState } from "react";

import * as format from "./format";

type Style = "time" | "day" | "dayAndTime" | "shortDay";

/**
 * A date in the reader's own timezone. Blank until it renders in the browser,
 * holding its line's height, and `after` (" · 18 min") shows with it so
 * nothing is left dangling before then.
 */
export function When({
  date,
  style,
  className,
  after,
}: {
  date: Date | string;
  style: Style;
  className?: string;
  after?: React.ReactNode;
}) {
  const [text, setText] = useState("");
  useEffect(() => {
    setText(format[style](new Date(date)));
  }, [date, style]);
  return (
    <span suppressHydrationWarning className={className}>
      {text ? (
        <>
          {text}
          {after}
        </>
      ) : (
        "\u00a0"
      )}
    </span>
  );
}
