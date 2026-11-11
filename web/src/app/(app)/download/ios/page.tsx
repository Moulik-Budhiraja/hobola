import { Page } from "~/app/_components/Page";
import { When } from "~/app/_components/When";
import { latestPhoneRelease } from "~/server/releases";

export const metadata = { title: "Install on iPhone" };
export const dynamic = "force-dynamic";

/**
 * Installs the iPhone app from Safari on the phone. It's signed for the
 * devices registered to the developer team, so the sidebar doesn't link here.
 */
export default async function PhoneDownloadPage() {
  const release = await latestPhoneRelease();
  return (
    <Page>
      <div className="flex flex-col items-center gap-2 pt-12 text-center">
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img src="/hobola.svg" alt="" width={96} height={96} />
        <h1 className="mt-4 font-serif text-[34px] leading-[1.15] tracking-[-0.02em]">
          Hobola for iPhone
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
              href={`itms-services://?action=download-manifest&url=${encodeURIComponent(release.manifest)}`}
              className="bg-accent mt-6 flex h-9 items-center rounded-full px-5 text-[14px] font-medium text-white hover:opacity-90"
            >
              Install
            </a>
          </>
        ) : (
          <p className="text-text-2">No release yet</p>
        )}
      </div>
    </Page>
  );
}
