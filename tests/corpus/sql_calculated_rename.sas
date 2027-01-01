/* SAS 9.4 M9. A renamed source column may be used directly in
   WHERE. Only an expression qualifies for CALCULATED.
   expect-rc: 1 */
data samples;
  input id x;
  datalines;
1 2
2 4
3 2
4 8
;
run;
proc sql;
  create table direct as select id,x as f from samples where f=2;
  create table computed as select id,x+0 as f from samples where calculated f=2;
quit;
data _null_; set direct; put 'DIRECT ' id= f=; run;
data _null_; set computed; put 'COMPUTED ' id= f=; run;
proc sql;
  select id,x as f from samples where calculated f=2;
quit;
