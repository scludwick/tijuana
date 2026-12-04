# plan_pdfs: pipeline status

Updated 2026-12-04 by comparing file stems (name minus extension).

| Item | Count |
|---|---|
| PDFs in `plan_pdfs/` | 922 |
| Step 01 `.txt` in `plan_txts_raw/` | 922 |
| Step 01 `.parquet` in `plan_txts_raw_pages/` | 922 |
| Step 02 `.parquet` in `plan_txts_clean/` | 922 |
| PDFs still to run | 0 |
| Output files with no corresponding PDF | 0 |

## Status

All 922 PDFs have been processed through steps 01 and 02. Nothing remains to run, and there are no orphan outputs.

## Notes

- Step 01 was run with a venv at `.venv-pipeline/` (pyarrow, pandas, pdf2image, pytesseract) plus Homebrew poppler and tesseract.
- OCR was needed for `Region_01_2013_..._Back_Cover`, `Region_16_2019_appendix`, and `Region_38_2007_combined`.
