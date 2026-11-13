import Link from "next/link";

/** A page that can't show what was asked for: a title, a line, and a way on. */
export function Problem({
  title,
  line,
  retry,
  standalone,
}: {
  title: string;
  line: string;
  /** Shows a Try Again button that calls this. */
  retry?: () => void;
  /** Fills the window, for pages outside the app's sidebar. */
  standalone?: boolean;
}) {
  return (
    <div
      className={`flex flex-col items-center gap-2 px-4 text-center ${standalone ? "min-h-dvh justify-center" : "pt-12"}`}
    >
      <h1 className="font-serif text-[34px] leading-[1.15] tracking-[-0.02em]">
        {title}
      </h1>
      <p className="text-text-2">{line}</p>
      <div className="mt-3 flex items-center gap-2">
        {retry && (
          <button
            type="button"
            onClick={retry}
            className="bg-accent flex h-7 items-center rounded-full px-3 font-medium text-white hover:opacity-90"
          >
            Try Again
          </button>
        )}
        <Link
          href="/"
          className="text-accent-text hover:bg-fill flex h-7 items-center rounded-md px-2"
        >
          Home
        </Link>
      </div>
    </div>
  );
}

/** Something that isn't there, or that this person can't see. The two look the same. */
export function Missing({ standalone }: { standalone?: boolean }) {
  return (
    <Problem
      title="Not found"
      line="This doesn't exist, or you can't see it."
      standalone={standalone}
    />
  );
}

/** A request that failed, which may work if tried again. */
export function Failed({
  retry,
  standalone,
}: {
  retry: () => void;
  standalone?: boolean;
}) {
  return (
    <Problem
      title="Couldn't load this"
      line="Something went wrong on the way."
      retry={retry}
      standalone={standalone}
    />
  );
}
