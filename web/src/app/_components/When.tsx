"use client";

import { useEffect, useState } from "react";

import * as format from "./format";

type Style = "time" | "day" | "dayAndTime" | "shortDay";

/** A date in the reader's own timezone. Blank until it renders in the browser. */
export function When({ date, style }: { date: Date | string; style: Style }) {
  const [text, setText] = useState("");
  useEffect(() => {
    setText(format[style](new Date(date)));
  }, [date, style]);
  return <span suppressHydrationWarning>{text}</span>;
}
