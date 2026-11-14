import { Page } from "./Page";

// What a page shows while its data loads: grey bars where its rows and text
// will be, at their sizes, pulsing slowly.

const pulse =
  "animate-pulse [animation-duration:2.4s] motion-reduce:animate-none";

function Bar({ className }: { className: string }) {
  return <span className={`bg-fill block rounded ${className}`} />;
}

/** A day's heading and its 52 pt rows, like the note lists. */
export function NoteRowsSkeleton({ rows = 6 }: { rows?: number }) {
  return (
    <div className={`flex flex-col gap-1 ${pulse}`} aria-hidden>
      <div className="flex h-[22px] items-start px-2 pt-1">
        <Bar className="h-3 w-16" />
      </div>
      {Array.from({ length: rows }, (_, index) => (
        <div key={index} className="flex h-[52px] items-center gap-3 px-2">
          <span className="w-15 shrink-0">
            <Bar className="size-6 rounded-full" />
          </span>
          <span className="flex min-w-0 flex-1 flex-col gap-2">
            <Bar className={`h-3 ${index % 2 ? "w-[38%]" : "w-[52%]"}`} />
            <Bar className={`h-2.5 ${index % 3 ? "w-[24%]" : "w-[30%]"}`} />
          </span>
          <Bar className="h-3 w-12 shrink-0" />
        </div>
      ))}
    </div>
  );
}

/** A list page: its centred heading, unless it's Home, then rows. */
export function ListSkeleton({
  header = true,
  path = false,
  rows = 6,
}: {
  header?: boolean;
  /** The line above the title that says where it is, as on a folder. */
  path?: boolean;
  rows?: number;
}) {
  return (
    <Page>
      {header && (
        <div
          className={`flex flex-col items-center gap-2 pt-12 ${pulse}`}
          aria-hidden
        >
          <Bar className="size-8 rounded-lg" />
          {path && (
            <span className="mt-2 flex h-[18px] items-center">
              <Bar className="h-3 w-24" />
            </span>
          )}
          <Bar className={`h-[39px] w-52 max-w-full ${path ? "" : "mt-2"}`} />
          <span className="flex h-[18px] items-center">
            <Bar className="h-3 w-44" />
          </span>
        </div>
      )}
      {rows > 0 && (
        <div className={header ? "mt-12" : "pt-4"}>
          <NoteRowsSkeleton rows={rows} />
        </div>
      )}
    </Page>
  );
}

/** A note: its bar, title, people and text, and the transcript beside it. */
export function NoteSkeleton() {
  return (
    <div
      className={`flex min-h-full flex-col lg:h-full lg:flex-row ${pulse}`}
      aria-hidden
    >
      <div className="min-w-0 flex-1">
        <div className="flex h-[52px] items-center px-4 sm:px-6">
          <Bar className="h-3 w-32" />
        </div>
        <div className="mx-auto max-w-[720px] px-4 pt-3 pb-16 sm:px-6">
          <Bar className="h-[39px] w-[70%]" />
          <Bar className="mt-3 h-3 w-48" />
          <div className="mt-4 flex gap-4">
            {[0, 1, 2].map((index) => (
              <span key={index} className="flex items-center gap-1.5">
                <Bar className="size-[18px] rounded-full" />
                <Bar className="h-3 w-14" />
              </span>
            ))}
          </div>
          <div className="mt-10 flex flex-col gap-3.5">
            {["w-[30%]", "w-[92%]", "w-[85%]", "w-[96%]", "w-[60%]"].map(
              (width, index) => (
                <Bar
                  key={index}
                  className={`${index === 0 ? "h-4" : "h-3.5"} ${width}`}
                />
              ),
            )}
            {["w-[24%]", "w-[88%]", "w-[94%]", "w-[45%]"].map(
              (width, index) => (
                <Bar
                  key={index}
                  className={`${index === 0 ? "mt-4 h-4" : "h-3.5"} ${width}`}
                />
              ),
            )}
          </div>
        </div>
      </div>
      <div className="border-line bg-pane border-t lg:w-[380px] lg:shrink-0 lg:border-t-0 lg:border-l">
        <div className="flex h-[52px] items-center px-4 sm:px-6">
          <Bar className="h-3 w-20" />
        </div>
        <div className="flex flex-col gap-4 px-4 pb-8 sm:px-6">
          {[0, 1, 2, 3, 4].map((index) => (
            <div key={index} className="flex flex-col gap-2">
              <Bar className="h-2.5 w-14" />
              <Bar className="h-3 w-full" />
              <Bar className={`h-3 ${index % 2 ? "w-[55%]" : "w-[80%]"}`} />
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}

/** The skeleton for whichever page an address opens. */
export function PageSkeleton({ pathname }: { pathname: string }) {
  if (pathname.startsWith("/notes/")) return <NoteSkeleton />;
  if (pathname === "/") return <ListSkeleton header={false} />;
  if (pathname === "/settings" || pathname.startsWith("/download")) {
    return <ListSkeleton rows={0} />;
  }
  if (pathname.includes("/folders/") || pathname.endsWith("/members")) {
    return <ListSkeleton path />;
  }
  return <ListSkeleton />;
}
