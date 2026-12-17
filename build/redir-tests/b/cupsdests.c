/* Lists the CUPS destinations FreeRDP would redirect (cupsGetDests), with printer-type flags.
 * Read-only: no job is created. */
#include <cups/cups.h>
#include <stdio.h>
#include <stdlib.h>
int main(void)
{
	cups_dest_t* d = NULL;
	int n = cupsGetDests(&d);
	for (int i = 0; i < n; i++)
	{
		const char* t = cupsGetOption("printer-type", d[i].num_options, d[i].options);
		const char* info = cupsGetOption("printer-info", d[i].num_options, d[i].options);
		unsigned long type = t ? strtoul(t, NULL, 0) : 0;
		printf("%-40s default=%d instance=%s discovered=%d temporary=%s info=%s\n", d[i].name, d[i].is_default,
		       d[i].instance ? d[i].instance : "-", (type & CUPS_PRINTER_DISCOVERED) != 0,
		       cupsGetOption("printer-is-temporary", d[i].num_options, d[i].options) ?: "-", info ? info : "-");
	}
	cupsFreeDests(n, d);
	return 0;
}
