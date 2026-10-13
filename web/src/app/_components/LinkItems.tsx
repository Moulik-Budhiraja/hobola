"use client";

import { Link as LinkIcon, Lock } from "lucide-react";

import {
  accessLabels,
  useCopyLink,
  useLinkTranscript,
  type Access,
} from "./links";
import { MenuItem, MenuLabel, MenuSeparator } from "./ui";

/** Whether the link shows the transcript, then who it's for. Choosing one copies it. */
export function CopyLinkItems({
  noteId,
  inSpace,
  close,
}: {
  noteId: string;
  inSpace: boolean;
  close: () => void;
}) {
  const copyLink = useCopyLink();
  const [transcript, setTranscript] = useLinkTranscript();
  return (
    <>
      <MenuItem checked={transcript} onClick={() => setTranscript(!transcript)}>
        Include transcript
      </MenuItem>
      <MenuSeparator />
      <MenuLabel>Copy link for</MenuLabel>
      {(Object.keys(accessLabels) as Access[])
        .filter((access) => inSpace || access !== "space")
        .map((access) => (
          <MenuItem
            key={access}
            icon={access === "space" ? Lock : LinkIcon}
            onClick={() => {
              close();
              copyLink(noteId, access, transcript);
            }}
          >
            {accessLabels[access]}
          </MenuItem>
        ))}
    </>
  );
}
