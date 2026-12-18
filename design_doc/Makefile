# Render the design document: run `make` after every change to rv32e_chip.tex
DOC = rv32e_chip

$(DOC).pdf: $(DOC).tex
	tectonic --keep-logs $<

.PHONY: clean
clean:
	rm -f $(DOC).pdf $(DOC).log
