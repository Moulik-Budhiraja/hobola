"use client";

import { Check, type LucideIcon } from "lucide-react";
import { useEffect, useLayoutEffect, useRef, useState } from "react";

import { initial } from "./format";

// The pieces the Mac app is built from: 13 pt text, 32 pt circles for
// people and folders, 52 pt rows, and menus that open beside what they belong to.

/** An SF Symbol–weight icon. */
export function Icon({
  icon: Glyph,
  size = 15,
  className,
}: {
  icon: LucideIcon;
  size?: number;
  className?: string;
}) {
  return (
    <Glyph
      size={size}
      strokeWidth={1.6}
      className={className}
      aria-hidden
      focusable={false}
    />
  );
}

/** A hue for someone known by name, the same as the Mac's `Theme.color(forName:)`. */
export function nameHue(name: string) {
  let hash = 0;
  for (const char of name.toLowerCase()) {
    hash = (hash * 31 + char.codePointAt(0)!) & 0x7fffffff;
  }
  return `var(--person-${(hash % 7) + 1})`;
}

/**
 * Up to three people in a note as overlapping circles, the first on top, the
 * same as the Mac's `FaceStack`. With more than three, the third circle
 * counts the rest. It is as wide for one person as for three, so titles
 * beside it line up.
 */
export function NoteAvatar({
  faces,
  fallback,
}: {
  faces: { name: string; slot: number | null }[];
  fallback: LucideIcon;
}) {
  const shown = faces.length > 3 ? faces.slice(0, 2) : faces;
  return (
    <span className="relative block h-6 w-15 shrink-0">
      {faces.length === 0 && (
        <span className="bg-fill text-text-2 flex size-6 items-center justify-center rounded-full">
          <Icon icon={fallback} size={12} />
        </span>
      )}
      {shown.map((face, index) => (
        <span
          key={index}
          className="ring-bg absolute top-0 flex size-6 items-center justify-center rounded-full text-[10px] font-semibold text-white ring-2"
          style={{
            left: `${index * 1.125}rem`,
            zIndex: 3 - index,
            background: face.slot
              ? `var(--person-${face.slot})`
              : "var(--text-3)",
          }}
        >
          {initial(face.name)}
        </span>
      ))}
      {faces.length > 3 && (
        <span
          className="bg-bg ring-bg text-text-2 absolute top-0 flex size-6 items-center justify-center rounded-full text-[10px] font-semibold ring-2"
          style={{ left: "2.25rem" }}
        >
          <span className="bg-fill flex size-full items-center justify-center rounded-full pl-[3px]">
            +{faces.length - 2}
          </span>
        </span>
      )}
    </span>
  );
}

/** A circle with an icon, for folders in a list. */
export function IconCircle({ icon }: { icon: LucideIcon }) {
  return (
    <span className="bg-fill text-text-2 flex size-8 shrink-0 items-center justify-center rounded-full">
      <Icon icon={icon} size={14} />
    </span>
  );
}

/**
 * A menu or panel that opens under its button and closes on a click
 * outside or Escape. `align` is the edge it lines up with.
 */
export function Popover({
  trigger,
  children,
  align = "right",
  width = 260,
  open: controlled,
  onOpenChange,
}: {
  trigger: (props: { open: boolean; toggle: () => void }) => React.ReactNode;
  children: (close: () => void) => React.ReactNode;
  align?: "left" | "right";
  width?: number;
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}) {
  const [uncontrolled, setUncontrolled] = useState(false);
  const open = controlled ?? uncontrolled;
  const setOpen = (value: boolean) => {
    setUncontrolled(value);
    onOpenChange?.(value);
  };
  const ref = useRef<HTMLDivElement>(null);
  // On a narrow window a menu can reach past the edge its button isn't on,
  // so it's moved back in by however much sticks out.
  const menu = useRef<HTMLDivElement>(null);
  const [shift, setShift] = useState(0);
  useLayoutEffect(() => {
    if (!open || !menu.current) return;
    const rect = menu.current.getBoundingClientRect();
    const margin = 12;
    const left = rect.left - shift;
    const right = rect.right - shift;
    const next =
      left < margin
        ? margin - left
        : right > window.innerWidth - margin
          ? window.innerWidth - margin - right
          : 0;
    if (Math.abs(next - shift) > 0.5) setShift(next);
  }, [open, shift, width]);
  useEffect(() => {
    if (!open) return;
    const close = (event: MouseEvent) => {
      if (!ref.current?.contains(event.target as Node)) setOpen(false);
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false);
    };
    document.addEventListener("mousedown", close);
    document.addEventListener("keydown", escape);
    return () => {
      document.removeEventListener("mousedown", close);
      document.removeEventListener("keydown", escape);
    };
  });
  return (
    <div ref={ref} className="relative">
      {trigger({ open, toggle: () => setOpen(!open) })}
      {open && (
        <div
          ref={menu}
          className={`border-line bg-menu absolute top-[calc(100%+4px)] z-30 max-w-[calc(100vw-24px)] rounded-[10px] border p-1 shadow-[0_8px_30px_rgb(0_0_0/0.18)] ${align === "right" ? "right-0" : "left-0"}`}
          style={{ width, translate: `${shift}px 0` }}
        >
          {children(() => setOpen(false))}
        </div>
      )}
    </div>
  );
}

export function MenuItem({
  icon,
  checked,
  danger,
  trailing,
  depth = 0,
  active,
  onClick,
  children,
}: {
  icon?: LucideIcon;
  checked?: boolean;
  danger?: boolean;
  trailing?: React.ReactNode;
  depth?: number;
  active?: boolean;
  onClick: () => void;
  children: React.ReactNode;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      className={`flex h-7 w-full items-center gap-2 rounded-md pr-2 text-left ${active ? "bg-fill" : "hover:bg-fill"} ${danger ? "text-danger" : ""}`}
      style={{ paddingLeft: 8 + depth * 16 }}
    >
      {icon && (
        <span className="text-text-2 flex w-[18px] shrink-0 justify-center">
          <Icon icon={icon} size={14} />
        </span>
      )}
      <span className="min-w-0 flex-1 truncate">{children}</span>
      {trailing !== undefined && (
        <span className="text-text-3 shrink-0 text-[11px] tabular-nums">
          {trailing}
        </span>
      )}
      {checked && (
        <Icon icon={Check} size={14} className="text-accent-text shrink-0" />
      )}
    </button>
  );
}

export function MenuLabel({ children }: { children: React.ReactNode }) {
  return (
    <div className="text-text-3 px-2 pt-2 pb-1 text-[11px] font-semibold">
      {children}
    </div>
  );
}

export function MenuSeparator() {
  return <div className="bg-line mx-1 my-1 h-px" />;
}

/** A plain toolbar button, like the Mac's borderless ones. */
export function ToolbarButton({
  icon,
  onClick,
  title,
  children,
  active,
}: {
  icon?: LucideIcon;
  onClick?: () => void;
  title?: string;
  children?: React.ReactNode;
  active?: boolean;
}) {
  return (
    <button
      type="button"
      title={title}
      onClick={onClick}
      className={`text-text-2 hover:text-text flex h-7 items-center gap-1.5 rounded-md px-2 ${active ? "bg-fill text-text" : "hover:bg-fill"}`}
    >
      {icon && <Icon icon={icon} size={15} />}
      {children}
    </button>
  );
}

/** The centred heading of a list page: an icon, the title and counts. */
export function PageHeader({
  icon,
  path,
  title,
  meta,
}: {
  icon: LucideIcon;
  path?: React.ReactNode;
  title: React.ReactNode;
  meta?: { icon: LucideIcon; text: string }[];
}) {
  return (
    <div className="flex flex-col items-center gap-2 pt-12 text-center">
      <span className="bg-fill flex size-8 items-center justify-center rounded-lg">
        <Icon icon={icon} size={15} />
      </span>
      {path && <div className="text-text-2 mt-2">{path}</div>}
      <h1
        className={`max-w-full font-serif text-[34px] leading-[1.15] tracking-[-0.02em] break-words ${path ? "" : "mt-2"}`}
      >
        {title}
      </h1>
      {meta && meta.length > 0 && (
        <div className="text-text-2 flex flex-wrap justify-center gap-x-3 gap-y-1">
          {meta.map((item) => (
            <span key={item.text} className="flex items-center gap-1.5">
              <Icon icon={item.icon} size={14} />
              {item.text}
            </span>
          ))}
        </div>
      )}
    </div>
  );
}

/** "3 notes", "1 note". */
export function plural(count: number, one: string, many = `${one}s`) {
  return `${count} ${count === 1 ? one : many}`;
}

/** A text field that saves on Enter or when it loses focus, and cancels on Escape. */
export function InlineName({
  placeholder,
  initialValue = "",
  onSubmit,
  onCancel,
  className = "",
}: {
  placeholder: string;
  initialValue?: string;
  onSubmit: (name: string) => void;
  onCancel: () => void;
  className?: string;
}) {
  const [value, setValue] = useState(initialValue);
  const done = useRef(false);
  const finish = (save: boolean) => {
    if (done.current) return;
    done.current = true;
    const name = value.trim();
    if (save && name && name !== initialValue) onSubmit(name);
    else onCancel();
  };
  return (
    <input
      autoFocus
      value={value}
      placeholder={placeholder}
      onChange={(e) => setValue(e.target.value)}
      onFocus={(e) => e.target.select()}
      onBlur={() => finish(true)}
      onKeyDown={(e) => {
        if (e.key === "Enter") finish(true);
        if (e.key === "Escape") finish(false);
      }}
      className={`bg-bg ring-accent w-full min-w-0 rounded-md px-2 py-1 ring-2 outline-none ${className}`}
    />
  );
}
