"use client";

import { useEffect, useState } from "react";

import { api } from "~/trpc/react";

import { useToast } from "./Toast";

export const accessLabels = {
  space: "People who can see it",
  signedIn: "Anyone at proletic.co",
  public: "Anyone with the link",
} as const;

export type Access = keyof typeof accessLabels;

const transcriptKey = "hobola.linkTranscript";

/** Whether new links show the transcript. Remembered in this browser. */
export function useLinkTranscript() {
  const [include, setInclude] = useState(true);
  useEffect(() => {
    try {
      setInclude(localStorage.getItem(transcriptKey) !== "false");
    } catch {}
  }, []);
  return [
    include,
    (value: boolean) => {
      setInclude(value);
      try {
        localStorage.setItem(transcriptKey, String(value));
      } catch {}
    },
  ] as const;
}

/**
 * Puts a link on the clipboard. Safari only lets a page write to the
 * clipboard during the click, so the link goes in as a promise the click
 * hands over before the server has made it.
 */
async function copyFrom(url: Promise<string>) {
  if (typeof ClipboardItem !== "undefined" && navigator.clipboard.write) {
    await navigator.clipboard.write([
      new ClipboardItem({
        "text/plain": url.then((u) => new Blob([u], { type: "text/plain" })),
      }),
    ]);
  } else {
    await navigator.clipboard.writeText(await url);
  }
}

/** Makes or reuses a share link for a note and copies it. */
export function useCopyLink() {
  const utils = api.useUtils();
  const toast = useToast();
  const create = api.notes.createLink.useMutation({
    onSuccess: (_data, input) => utils.notes.links.invalidate({ id: input.id }),
  });
  return (id: string, access: Access, transcript: boolean) => {
    const url = create
      .mutateAsync({ id, access, transcript })
      .then(({ token }) => `${location.origin}/s/${token}`);
    copyFrom(url).then(
      () => toast("Link copied"),
      () => toast("Couldn't copy the link"),
    );
  };
}

export function useCopyText() {
  const toast = useToast();
  return (text: string, message = "Copied") => {
    navigator.clipboard.writeText(text).then(
      () => toast(message),
      () => toast("Couldn't copy"),
    );
  };
}
