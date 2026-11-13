"use client";

import {
  createContext,
  useCallback,
  useContext,
  useRef,
  useState,
} from "react";

const ToastContext = createContext<(text: string) => void>(() => undefined);

/** A short message at the bottom of the window, like "Link copied". */
export function ToastProvider({ children }: { children: React.ReactNode }) {
  const [text, setText] = useState<string | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const show = useCallback((message: string) => {
    setText(message);
    clearTimeout(timer.current);
    timer.current = setTimeout(() => setText(null), 1800);
  }, []);
  return (
    <ToastContext.Provider value={show}>
      {children}
      {text && (
        <div className="pointer-events-none fixed inset-x-0 bottom-6 z-50 flex justify-center print:hidden">
          <div className="bg-text text-bg rounded-full px-3.5 py-1.5 font-medium shadow-lg">
            {text}
          </div>
        </div>
      )}
    </ToastContext.Provider>
  );
}

export function useToast() {
  return useContext(ToastContext);
}
