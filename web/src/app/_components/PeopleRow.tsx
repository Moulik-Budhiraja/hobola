"use client";

import { useRouter } from "next/navigation";

import type { Person } from "~/server/library";
import { api } from "~/trpc/react";

import { firstName, initial, personHue } from "./format";
import { useToast } from "./Toast";

/**
 * Who was there. People not linked to an account show the name the owner
 * gave them, and anyone reading can say that person is them.
 */
export function PeopleRow({
  noteId,
  people,
  ownerName,
  viewerId,
  viewerName,
}: {
  noteId: string;
  people: Person[];
  ownerName: string;
  viewerId: string | null;
  viewerName?: string;
}) {
  const router = useRouter();
  const utils = api.useUtils();
  const toast = useToast();
  // In the app the note is in the cache and changes there at once. A shared
  // link's page came from the server, so it reloads instead.
  const claim = api.notes.claim.useMutation({
    onMutate: async (input) => {
      await utils.notes.get.cancel({ id: noteId });
      const previous = utils.notes.get.getData({ id: noteId });
      if (previous) {
        utils.notes.get.setData(
          { id: noteId },
          {
            ...previous,
            people: previous.people.map((p) =>
              p.handle !== input.handle
                ? p
                : input.claimed
                  ? {
                      ...p,
                      memberId: viewerId,
                      linkedBy: "claim" as const,
                      // First names in notes, as the server sends them.
                      name: firstName(viewerName ?? p.label),
                      fullName: viewerName ?? p.label,
                    }
                  : {
                      ...p,
                      memberId: null,
                      linkedBy: null,
                      name: firstName(p.label),
                      fullName: p.label,
                    },
            ),
          },
        );
      }
      return { previous };
    },
    onError: (_error, input, context) => {
      if (context?.previous) {
        utils.notes.get.setData({ id: noteId }, context.previous);
      }
      toast(
        input.claimed ? "Couldn't link you to them" : "Couldn't unlink you",
      );
    },
    onSettled: () => {
      if (utils.notes.get.getData({ id: noteId })) {
        void utils.notes.get.invalidate({ id: noteId });
        void utils.notes.list.invalidate();
      } else router.refresh();
    },
  });
  const shown = people
    .filter((p) => p.isOwner || p.handle.startsWith("S"))
    .sort((a, b) => Number(a.isOwner) - Number(b.isOwner));
  const viewerIsIn = people.some((p) => p.memberId === viewerId);

  return (
    <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
      {shown.map((person) => {
        const color = person.isOwner
          ? "var(--text-3)"
          : personHue(person.handle);
        const canClaim =
          viewerId && !viewerIsIn && !person.memberId && !person.isOwner;
        const canUnclaim =
          person.linkedBy === "claim" && person.memberId === viewerId;
        return (
          <span key={person.handle} className="flex items-center gap-1.5">
            <span
              className="flex size-[18px] items-center justify-center rounded-full text-[10px] font-semibold text-white"
              style={{
                background: person.memberId ? color : "transparent",
                boxShadow: person.memberId
                  ? undefined
                  : `inset 0 0 0 1px ${color}`,
                color: person.memberId ? "white" : color,
              }}
            >
              {initial(person.name)}
            </span>
            <span
              className={person.memberId ? "" : "text-text-2"}
              title={
                person.memberId
                  ? person.label !== person.name && !person.isOwner
                    ? `${ownerName} calls them ${person.label}`
                    : undefined
                  : `${ownerName} calls them ${person.label}. Not linked to an account.`
              }
            >
              {person.memberId ? person.name : `${person.name}?`}
            </span>
            {canClaim && (
              <button
                className="text-accent-text text-[12px] hover:underline disabled:opacity-50 print:hidden"
                onClick={() =>
                  claim.mutate({
                    id: noteId,
                    handle: person.handle,
                    claimed: true,
                  })
                }
              >
                That&apos;s me
              </button>
            )}
            {canUnclaim && (
              <button
                className="text-text-2 text-[12px] hover:underline disabled:opacity-50 print:hidden"
                onClick={() =>
                  claim.mutate({
                    id: noteId,
                    handle: person.handle,
                    claimed: false,
                  })
                }
              >
                Not me
              </button>
            )}
          </span>
        );
      })}
    </div>
  );
}
