/** A page in the main column: a 52 pt bar for its actions, then a centred column, as on the Mac. */
export function Page({
  actions,
  children,
}: {
  actions?: React.ReactNode;
  children: React.ReactNode;
}) {
  return (
    <div className="px-4 pb-16 md:px-12">
      <div className="flex h-[52px] items-center justify-end gap-1">
        {actions}
      </div>
      <div className="mx-auto max-w-[720px]">{children}</div>
    </div>
  );
}
