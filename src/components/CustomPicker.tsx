import { useEffect, useRef, type KeyboardEvent } from "react";
import { Check, ChevronDown } from "lucide-react";

export type PickerOption = {
  value: string;
  label: string;
  description?: string;
  disabled?: boolean;
};

type CustomPickerProps = {
  value: string;
  options: PickerOption[];
  onChange: (value: string) => void;
  label: string;
  placeholder?: string;
  disabled?: boolean;
  className?: string;
};

export function CustomPicker({
  value,
  options,
  onChange,
  label,
  placeholder = "Choose an option…",
  disabled = false,
  className = "",
}: CustomPickerProps) {
  const pickerRef = useRef<HTMLDetailsElement>(null);
  const optionRefs = useRef<Array<HTMLButtonElement | null>>([]);
  const selected = options.find(option => option.value === value);

  useEffect(() => {
    const closeOnOutsideClick = (event: PointerEvent) => {
      if (pickerRef.current && !pickerRef.current.contains(event.target as Node)) {
        pickerRef.current.open = false;
      }
    };
    const closeOnEscape = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape" && pickerRef.current?.open) {
        pickerRef.current.open = false;
        pickerRef.current.querySelector("summary")?.focus();
      }
    };
    document.addEventListener("pointerdown", closeOnOutsideClick);
    document.addEventListener("keydown", closeOnEscape);
    return () => {
      document.removeEventListener("pointerdown", closeOnOutsideClick);
      document.removeEventListener("keydown", closeOnEscape);
    };
  }, []);

  const handleOptionKeyDown = (event: KeyboardEvent<HTMLButtonElement>, index: number) => {
    let nextIndex = index;
    if (event.key === "ArrowDown") nextIndex = Math.min(options.length - 1, index + 1);
    else if (event.key === "ArrowUp") nextIndex = Math.max(0, index - 1);
    else if (event.key === "Home") nextIndex = 0;
    else if (event.key === "End") nextIndex = options.length - 1;
    else return;
    event.preventDefault();
    const candidates = options.map((option, optionIndex) => ({ option, optionIndex }));
    const enabled = candidates.filter(item => !item.option.disabled);
    const target = event.key === "ArrowUp"
      ? [...enabled].reverse().find(item => item.optionIndex <= nextIndex)
      : enabled.find(item => item.optionIndex >= nextIndex);
    const fallback = event.key === "ArrowUp" ? enabled[0] : enabled[enabled.length - 1];
    if (target ?? fallback) optionRefs.current[(target ?? fallback)!.optionIndex]?.focus();
  };

  return (
    <details className={`custom-picker ${className}`} ref={pickerRef}>
      <summary aria-label={label} aria-haspopup="listbox" className="custom-picker-trigger" onClick={event => { if (disabled) event.preventDefault(); }}>
        <span>{selected?.label ?? placeholder}</span>
        <ChevronDown size={15} aria-hidden="true" />
      </summary>
      <div className="custom-picker-menu" role="listbox" aria-label={label}>
        {options.map((option, index) => (
          <button
            type="button"
            role="option"
            aria-selected={option.value === value}
            key={option.value}
            ref={element => { optionRefs.current[index] = element; }}
            disabled={disabled || option.disabled}
            className={`custom-picker-option ${option.value === value ? "chosen" : ""}`}
            onKeyDown={event => handleOptionKeyDown(event, index)}
            onClick={() => {
              onChange(option.value);
              if (pickerRef.current) pickerRef.current.open = false;
              pickerRef.current?.querySelector("summary")?.focus();
            }}
          >
            <span>{option.label}{option.description && <small>{option.description}</small>}</span>
            {option.value === value && <Check size={15} aria-hidden="true" />}
          </button>
        ))}
      </div>
    </details>
  );
}
