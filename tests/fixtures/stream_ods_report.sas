/* SAS OnDemand 9.4 M9. Only temporary WORK members are used. */
data work.xrw;
length g $1;
input b g $ x w f;
datalines;
1 A 1 1 1
1 B 0 0 1
1 A 3 3 1
1 A 7 0 2
1 B 5 -1 1
1 A 8 . 1
1 A . 1 1
2 C 1 1 1
2 C 2 0 1
2 C 5 1 2
2 D 2 . 1
2 D . . 1
2 E 2 0.1 1
2 E 5 0.2 1
2 E 9 0.3 1
;
run;
%macro xr(s,opt=,stmt=);
ods output Summary=work.xr&s;
proc means data=work.xrw n nmiss sumwgt sum mean std min max css uss p25 median p75 p95 &opt;
by b;class g;var x;weight w; &stmt;
run;
ods output close;
data _null_;set work.xr&s;put "XR&s " b g nobs x_n x_nmiss x_sumwgt x_sum x_mean x_stddev x_min x_max x_css x_uss x_p25 x_median x_p75 x_p95;run;
%mend;
%xr(Z)
%xr(E,opt=exclnpwgt)
%xr(F,stmt=freq f)
