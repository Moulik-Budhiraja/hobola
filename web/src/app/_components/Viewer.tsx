"use client";

import { createContext, useContext } from "react";

export type Viewer = { id: string; name: string; email: string };

const ViewerContext = createContext<Viewer | null>(null);

/** Who is signed in, for everything under the app's layout. */
export function ViewerProvider({
  viewer,
  children,
}: {
  viewer: Viewer;
  children: React.ReactNode;
}) {
  return (
    <ViewerContext.Provider value={viewer}>{children}</ViewerContext.Provider>
  );
}

export function useViewer() {
  const viewer = useContext(ViewerContext);
  if (!viewer) throw new Error("useViewer outside ViewerProvider");
  return viewer;
}
