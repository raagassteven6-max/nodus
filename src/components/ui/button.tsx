import * as React from "react";
import { Slot } from "@radix-ui/react-slot";
import { cva, type VariantProps } from "class-variance-authority";
import { cn } from "../../lib/cn";

const buttonVariants = cva("inline-flex items-center justify-center gap-2 whitespace-nowrap rounded-md text-xs font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 disabled:pointer-events-none disabled:opacity-50", {
  variants: {
    variant: { default: "bg-blue-600 text-white hover:bg-blue-500", secondary: "border border-[#2a3b51] bg-[#172334] text-slate-200 hover:bg-[#203149]", ghost: "text-slate-400 hover:bg-slate-800 hover:text-white", outline: "border border-[#2a3b51] bg-transparent text-slate-200 hover:bg-slate-800" },
    size: { default: "h-9 px-4", sm: "h-8 px-3", icon: "h-8 w-8" }
  }, defaultVariants: { variant: "default", size: "default" }
});
export interface ButtonProps extends React.ButtonHTMLAttributes<HTMLButtonElement>, VariantProps<typeof buttonVariants> { asChild?: boolean }
export const Button = React.forwardRef<HTMLButtonElement,ButtonProps>(({className,variant,size,asChild=false,...props},ref)=>{const Comp=asChild?Slot:"button";return <Comp ref={ref} className={cn(buttonVariants({variant,size,className}))} {...props}/>});
Button.displayName="Button";
