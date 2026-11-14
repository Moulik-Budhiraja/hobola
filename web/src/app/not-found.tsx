import { Missing } from "~/app/_components/Problem";

export const metadata = { title: "Not found" };

/** An address with nothing at it, or a share link that was turned off. */
export default function NotFound() {
  return <Missing standalone />;
}
