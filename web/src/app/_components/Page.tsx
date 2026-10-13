/** A list page: a bar with a title and actions, then a centred column. */
export function Page({
  title,
  actions,
  children,
}: {
  title: React.ReactNode;
  actions?: React.ReactNode;
  children: React.ReactNode;
}) {
  return (
    <div className="mx-auto max-w-[720px] px-6 pb-16">
      <div className="flex min-h-[52px] items-center justify-end gap-4">
        {actions}
      </div>
      <h1 className="font-serif text-[34px] leading-[1.15] tracking-[-0.02em]">
        {title}
      </h1>
      <div className="mt-8">{children}</div>
    </div>
  );
}
