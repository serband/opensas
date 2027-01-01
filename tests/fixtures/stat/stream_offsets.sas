/* Reproducible GENMOD checks. All work tables are temporary. */
%put OSVERSION=&sysvlong4;
data work.osrates;
  input x y exposure;
  if exposure>0 then off=log(exposure);
  datalines;
-1 1 1
-1 4 2
0 4 1
0 5 2
1 9 2
1 8 1
1 . 3
1 . 6
0 99 0
0 99 -1
0 99 .
;
run;
data work.osover;
  input x y w f;
  z=y+1;
  datalines;
-1 0 1 1
-1 1 2 2
-1 9 1 1
-1 2 2 1
0 0 1 1
0 2 1 2
0 14 2 1
0 4 1 1
1 1 2 1
1 2 1 1
1 19 1 2
1 6 1 1
;
run;
%macro osgen(id,table,resp,terms,options=,weighted=0);
proc genmod data=work.&table;
  %if &weighted %then %do;
    weight w;
    freq f;
  %end;
  model &resp=&terms / &options covb maxiter=200 converge=1e-10;
  ods output ParameterEstimates=work.ospa&id Modelfit=work.osmf&id CovB=work.oscv&id;
  output out=work.ospred&id pred=mu xbeta=eta stdxbeta=se resraw=raw;
run;
data _null_; set work.ospa&id;
  put "OS&id P " parameter estimate best18. '|' stderr best18. '|' lowerwaldcl best18. '|' upperwaldcl best18.;
run;
data _null_; set work.osmf&id;
  put "OS&id M " criterion value best18.;
run;
data _null_; set work.oscv&id;
  put "OS&id C " (_numeric_)(best18. +1);
run;
%if &id=1 %then %do;
data _null_; set work.ospred&id;
  put "OS1 Y " x y mu best18. '|' eta best18. '|' se best18. '|' raw best18.;
run;
%end;
%mend;
%osgen(1,osrates,y,x,options=dist=poisson link=log offset=off);
%osgen(2,osrates,y,,options=dist=poisson link=log offset=off);
%osgen(3,osover,z,x,options=dist=poisson link=identity);
%osgen(4,osover,z,x,options=dist=gamma link=power(-1));
%osgen(5,osover,z,x,options=dist=normal link=log);
%osgen(6,osover,y,x,options=dist=negbin link=log);
%osgen(7,osover,y,x,options=dist=negbin link=log,weighted=1);
%osgen(8,osrates(where=(exposure>0)),y,x,options=dist=poisson link=log);
data work.osstep;
  do x=-1 to 1;
    y=ifn(x=1,100,1);
    output;
  end;
run;
%osgen(9,osstep,y,x,options=dist=poisson link=identity);
/* Combined exposure and estimated dispersion. */
data work.osextra;
  set work.osover;
  array times[12] _temporary_ (1 2 2 1 1 2 1 2 2 1 1 2);
  off=log(times[_n_]);
run;
%osgen(10,osextra,y,x,options=dist=negbin link=log offset=off,weighted=1);

/* Intentional warnings on M9. These two fits have no valid Wald reference. */
data work.osbound;
  do y=1,2,2,3; output; end;
run;
proc genmod data=work.osbound;
  model y= / dist=negbin link=log covb;
  ods output ParameterEstimates=work.osbp;
run;
data _null_; set work.osbp;
  put 'OSBOUND ' parameter estimate best18. '|' stderr best18.;
run;
proc genmod data=work.osstep;
  model y=x / dist=poisson link=identity maxiter=1;
run;
%put OSEXTRADONE;
