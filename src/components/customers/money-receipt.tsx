"use client";

import { PrintSheet } from "@/components/print/print-sheet";
import { takaInWords } from "@/lib/invoice";
import { formatDay, formatTaka } from "@/lib/sale";
import type { PaymentReceipt } from "@/lib/types";
import { cn } from "@/lib/utils";

const METHODS: Record<string, string> = {
  cash: "Cash", bkash: "bKash", nagad: "Nagad", card: "Card", rocket: "Rocket",
  bank: "Bank transfer", cheque: "Cheque",
};

/**
 * The money receipt: what the customer gets when they pay.
 *
 * It carries BOTH numbers. Ours is handed out per branch and can never be repeated, so
 * it is the one that identifies the payment here. Theirs is the number on the paper
 * receipt book the collector signed in front of them, and it is the one their accounts
 * department will quote back when they ring about a figure — a receipt that showed only
 * one of the two would be useless to whichever side was holding the other.
 */
export function MoneyReceipt({ receipt, copy }: { receipt: PaymentReceipt; copy?: boolean }) {
  return (
    <PrintSheet
      align="centre"
      title="Money Receipt"
      subtitle={copy ? "COPY — not the original" : undefined}
      className="flex flex-col gap-3 rounded-xl border border-line bg-surface p-6 print:border-0 print:p-0"
      footNote={
        <div className="flex justify-between gap-8 pt-10 text-[12px]">
          <p className="border-t border-ink pt-1">Received by</p>
          <p className="border-t border-ink pt-1 text-right">Paid by, with date</p>
        </div>
      }
    >
      <dl className="border border-ink text-[13px]">
        <Row label="Receipt No." value={<span className="code font-semibold">{receipt.receiptNo}</span>} />
        <Row
          label="Receipt Book No."
          value={<span className="code">{receipt.receiptBookNo ?? ""}</span>}
        />
        <Row label="Date" value={<span className="num">{formatDay(`${receipt.paidOn}T06:00:00Z`)}</span>} />
        <Row label="Received from" value={<span className="font-semibold">{receipt.customer}</span>} />
        {receipt.customerAddress && <Row label="Address" value={receipt.customerAddress} />}
        <Row label="Against PO No." value={<span className="code">{receipt.poNo ?? ""}</span>} />
        <Row
          label="Method"
          value={<>
            {METHODS[receipt.method] ?? receipt.method}
            {receipt.reference && <span className="num"> · {receipt.reference}</span>}
          </>}
        />
        <Row label="Received by" value={receipt.takenBy} last />
      </dl>

      <div className="flex flex-wrap items-start gap-4">
        <p className="flex-1 pt-1 text-[13px]">
          Taka in word : <span className="font-semibold">{takaInWords(receipt.amount)}</span> Only
        </p>
        <dl className="w-[280px] shrink-0 text-[13px]">
          <Sum label="Amount received" value={formatTaka(receipt.amount)} strong />
          <Sum label="Was owed" value={formatTaka(receipt.wasOwed)} />
          <Sum label="Still owed" value={formatTaka(receipt.owed)} strong />
        </dl>
      </div>
    </PrintSheet>
  );
}

function Row({ label, value, last }: {
  label: string; value: React.ReactNode; last?: boolean;
}) {
  return (
    <div className={cn("flex", !last && "border-b border-ink")}>
      <dt className="w-40 shrink-0 border-r border-ink p-1 font-semibold">{label}</dt>
      <dd className="min-w-0 flex-1 p-1">{value}</dd>
    </div>
  );
}

function Sum({ label, value, strong }: { label: string; value: string; strong?: boolean }) {
  return (
    <div className={cn("flex justify-between gap-4 py-0.5", strong && "border-t border-ink font-bold")}>
      <dt>{label}</dt>
      <dd className="num">{value}</dd>
    </div>
  );
}
