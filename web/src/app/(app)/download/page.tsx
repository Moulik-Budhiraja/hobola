import { Page } from "~/app/_components/Page";
import { When } from "~/app/_components/When";
import { latestRelease } from "~/server/releases";

export const metadata = { title: "Download" };
export const dynamic = "force-dynamic";

export default async function DownloadPage() {
  const release = await latestRelease();
  return (
    <Page>
      <div className="flex flex-col items-center gap-2 pt-12 text-center">
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img src="/hobola.svg" alt="" width={96} height={96} />
        <h1 className="mt-4 font-serif text-[34px] leading-[1.15] tracking-[-0.02em]">
          Hobola for Mac
        </h1>
        {release ? (
          <>
            <p className="text-text-2">
              Version {release.version}
              {release.date && (
                <>
                  {" · "}
                  <When date={release.date} style="shortDay" />
                </>
              )}
              {release.bytes > 0 &&
                ` · ${(release.bytes / 1_000_000).toFixed(1)} MB`}
            </p>
            <a
              href={new URL(release.url).pathname}
              className="bg-accent mt-6 flex h-9 items-center rounded-full px-5 text-[14px] font-medium text-white hover:opacity-90"
            >
              Download
            </a>
            <p className="text-text-2 mt-6 max-w-[360px]">
              macOS {release.minimumSystemVersion ?? "14.0"} or later on Apple
              silicon. Open the disk image and drag Hobola to Applications. It
              updates itself after that.
            </p>
          </>
        ) : (
          <p className="text-text-2">No release yet</p>
        )}
      </div>
    </Page>
  );
}
