/* SAS OnDemand 9.4 M9. See check_ods.py for the expected Summary rows. */
data work.oxsrc;
  length grp $3;
  input b grp $ Amt y;
  label Amt='Amount' grp='Category';
  datalines;
1 A 1 10
1 A 3 .
1 B . 20
2 B 5 .
2 C . .
;
run;
ods exclude all;
ods output Summary=work.oxdef;
proc means data=work.oxsrc;
  var Amt;
run;
ods output close;
data _null_;
  set work.oxdef;
  put 'XODS DEF ' Amt_N= Amt_Mean= Amt_StdDev= Amt_Min= Amt_Max=;
run;
ods output Summary=work.oxcl;
proc means data=work.oxsrc sum mean std n nmiss min max;
  class grp;
  var Amt y;
run;
ods output close;
data _null_;
  set work.oxcl;
  put 'XODS CL ' grp= NObs= VName_Amt= Label_Amt= Amt_Sum= Amt_Mean= Amt_N= Amt_NMiss= Amt_Min= Amt_Max=;
  put 'XODS Y ' grp= VName_y= Label_y= y_Sum= y_Mean= y_StdDev= y_N= y_NMiss= y_Min= y_Max=;
  if grp='A' then do;
    if missing(Amt_StdDev) or abs(Amt_StdDev-sqrt(2))>1e-12 then put 'XODS WRONG STD';
  end;
  else if not missing(Amt_StdDev) then put 'XODS WRONG STD';
run;
ods output Summary=work.oxby;
proc summary data=work.oxsrc print n sum;
  by b;
  var Amt;
run;
ods output close;
data _null_;
  set work.oxby;
  put 'XODS BY ' b= Amt_N= Amt_Sum=;
run;
ods exclude none;
