"use client";

import { Menu } from "lucide-react";
import { usePathname } from "next/navigation";
import { useEffect, useState } from "react";

import { SearchField, SearchSwitch } from "./Search";
import { Sidebar } from "./Sidebar";
import { Icon } from "./ui";

/**
 * The sidebar beside the page. On a phone the sidebar is a drawer instead: a
 * slim bar on top has a button that slides it in over the page, and it
 * closes on going somewhere, Escape, or a tap outside it.
 */
export function Shell({
  collapsed,
  children,
}: {
  /** The folders closed in the sidebar, from the cookie. */
  collapsed: string[];
  children: React.ReactNode;
}) {
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  useEffect(() => setOpen(false), [pathname]);
  useEffect(() => {
    if (!open) return;
    const escape = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false);
    };
    document.addEventListener("keydown", escape);
    return () => document.removeEventListener("keydown", escape);
  }, [open]);

  return (
    <div className="flex h-dvh flex-col md:flex-row print:block print:h-auto">
      <header className="bg-sidebar border-line flex h-11 shrink-0 items-center gap-1.5 border-b px-2 md:hidden print:hidden">
        <button
          type="button"
          title="Menu"
          aria-label="Menu"
          aria-expanded={open}
          onClick={() => setOpen(true)}
          className="text-text-2 hover:bg-fill flex size-8 shrink-0 items-center justify-center rounded-md"
        >
          <Icon icon={Menu} size={18} />
        </button>
        <SearchField className="h-8 min-w-0 flex-1" />
      </header>
      <div
        aria-hidden
        onClick={() => setOpen(false)}
        className={`fixed inset-0 z-40 bg-black/25 transition-opacity duration-200 md:hidden print:hidden ${open ? "opacity-100" : "pointer-events-none opacity-0"}`}
      />
      <div
        // A link in the drawer closes it, even one to the page already showing.
        onClick={(event) => {
          if ((event.target as HTMLElement).closest("a")) setOpen(false);
        }}
        className={`shrink-0 max-md:fixed max-md:inset-y-0 max-md:left-0 max-md:z-50 max-md:w-[272px] max-md:max-w-[85vw] max-md:shadow-[0_8px_30px_rgb(0_0_0/0.18)] max-md:transition-[translate,visibility] max-md:duration-200 md:w-[240px] print:hidden ${open ? "" : "max-md:invisible max-md:-translate-x-full"}`}
      >
        <Sidebar collapsed={collapsed} />
      </div>
      <SearchSwitch>{children}</SearchSwitch>
    </div>
  );
}
