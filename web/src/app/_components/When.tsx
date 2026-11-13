"use client";

import { useEffect, useState } from "react";

import * as format from "./format";

type Style = "time" | "day" | "dayAndTime" | "shortDay";

/** A date in the reader's own timezone. Blank until it renders in the browser. */
export function When({
  date,
  style,
  className,
}: {
  date: Date | string;
  style: Style;
  className?: string;
}) {
  const [text, setText] = useState("");
  useEffect(() => {
    setText(format[style](new Date(date)));
  }, [date, style]);
  return (
    <span suppressHydrationWarning className={className}>
      {text}
    </span>
  );
}
