// Same wording as the Mac app's `Format`.

/** "51m", "1h 05m". */
export function duration(seconds: number) {
  const minutes = Math.max(Math.round(seconds / 60), seconds > 0 ? 1 : 0);
  if (minutes < 60) return `${minutes}m`;
  const rest = minutes % 60;
  return rest === 0
    ? `${Math.floor(minutes / 60)}h`
    : `${Math.floor(minutes / 60)}h ${String(rest).padStart(2, "0")}m`;
}

/** "18 min". */
export function minutes(seconds: number) {
  return `${Math.max(Math.round(seconds / 60), 1)} min`;
}

/** "2:31 PM". */
export function time(date: Date) {
  return date.toLocaleTimeString(undefined, {
    hour: "numeric",
    minute: "2-digit",
  });
}

/** "Tue 6 Oct", with the year when it isn't this one. */
export function shortDay(date: Date) {
  const sameYear = date.getFullYear() === new Date().getFullYear();
  return date.toLocaleDateString(undefined, {
    weekday: "short",
    day: "numeric",
    month: "short",
    year: sameYear ? undefined : "numeric",
  });
}

/** "Today", "Yesterday" or "Thu 8 Oct". */
export function day(date: Date) {
  const start = (d: Date) =>
    new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const days = Math.round((start(new Date()) - start(date)) / 86_400_000);
  if (days === 0) return "Today";
  if (days === 1) return "Yesterday";
  return shortDay(date);
}

/** The time today, "Yesterday", the weekday this past week, or "Tue 6 Oct". */
export function lastTalked(date: Date) {
  const start = (d: Date) =>
    new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
  const days = Math.round((start(new Date()) - start(date)) / 86_400_000);
  if (days === 0) return time(date);
  if (days === 1) return "Yesterday";
  if (days > 1 && days < 7) {
    return date.toLocaleDateString(undefined, { weekday: "long" });
  }
  return shortDay(date);
}

/** "Today, 4:10 PM". */
export function dayAndTime(date: Date) {
  return `${day(date)}, ${time(date)}`;
}

/**
 * Which of the seven person hues a voice gets, the same as on the Mac that
 * recorded it: S1 the first, S8 the first again. Null for the owner and
 * anything that isn't a numbered speaker, which are grey.
 */
export function speakerSlot(handle: string) {
  const number = /^S(\d+)$/.exec(handle)?.[1];
  return number ? ((Number(number) - 1) % 7) + 1 : null;
}

export function personHue(handle: string) {
  const slot = speakerSlot(handle);
  return slot ? `var(--person-${slot})` : "var(--text-3)";
}

export function initial(name: string) {
  return (name.trim()[0] ?? "?").toUpperCase();
}

/** The first word of a name. Labels for unnamed voices stay whole. */
export function firstName(name: string) {
  if (/^(Speaker \d+|Unknown voice|Me)$/.test(name.trim())) return name;
  const first = name.trim().split(/\s+/)[0];
  if (!first) return name;
  return first;
}
