import { connectorsRouter } from "~/server/api/routers/connectors";
import { devicesRouter } from "~/server/api/routers/devices";
import { foldersRouter } from "~/server/api/routers/folders";
import { notesRouter } from "~/server/api/routers/notes";
import { spacesRouter } from "~/server/api/routers/spaces";
import { createCallerFactory, createTRPCRouter } from "~/server/api/trpc";

export const appRouter = createTRPCRouter({
  spaces: spacesRouter,
  folders: foldersRouter,
  notes: notesRouter,
  devices: devicesRouter,
  connectors: connectorsRouter,
});

export type AppRouter = typeof appRouter;

export const createCaller = createCallerFactory(appRouter);
