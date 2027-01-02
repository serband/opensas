/* Documented SAS 9.4 ODS output table still unsupported by OpenSAS.
   expect-rc: 2 */
data a;
  x = 1;
run;
proc print data=a;
run;
ods output EquivLimits=s;
