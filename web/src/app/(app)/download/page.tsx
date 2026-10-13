import { Page } from "~/app/_components/Page";
import { When } from "~/app/_components/When";
import { latestRelease } from "~/server/releases";
import { requireUser } from "~/server/session";

export const metadata = { title: "Download" };
export const dynamic = "force-dynamic";

export default async function DownloadPage() {
  await requireUser("/download");
  const release = await latestRelease();
  return (
    <Page title="Hobola for Mac">
      {/* eslint-disable-next-line @next/next/no-img-element */}
      <img src="/hobola.svg" alt="" width={96} height={96} className="mb-8" />
      {release ? (
        <div className="flex flex-col items-start gap-4">
          <a
            href={new URL(release.url).pathname}
            className="bg-accent rounded-lg px-4 py-2 text-[14px] font-medium text-white"
          >
            Download
          </a>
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
            {` · macOS ${release.minimumSystemVersion ?? "14.0"} or later, Apple silicon`}
          </p>
          <p className="text-text-2">
            Open the disk image and drag Hobola to Applications. It updates
            itself after that.
          </p>
        </div>
      ) : (
        <p className="text-text-2">No release yet</p>
      )}
    </Page>
  );
}
